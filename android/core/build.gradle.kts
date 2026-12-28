import groovy.json.JsonSlurper
import org.gradle.process.ExecSpec
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import java.io.ByteArrayOutputStream
import javax.inject.Inject

plugins {
    id("com.android.library")
}

// Must equal Target.forPlatform("android") in setup_hooks, which writes libclash.so only for the platforms being built.
val coreAbiByPlatform =
    linkedMapOf("android-arm" to "armeabi-v7a", "android-arm64" to "arm64-v8a", "android-x64" to "x86_64")
val coreAbis =
    (rootProject.findProperty("target-platform") as String?)
        ?.split(",")
        ?.map { coreAbiByPlatform[it.trim()] ?: throw GradleException("No Core for Flutter target platform $it") }
        ?: coreAbiByPlatform.values.toList()

android {
    namespace = "cc.chenx.flclash.core"
    compileSdk = libs.versions.compileSdk.get().toInt()
    compileSdkMinor = libs.versions.compileSdkMinor.get().toInt()
    ndkVersion = libs.versions.ndkVersion.get()

    defaultConfig {
        minSdk = libs.versions.minSdk.get().toInt()
        consumerProguardFiles("consumer-rules.pro")

        ndk {
            abiFilters += coreAbis
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        // Unit tests live under android/tests/ instead of each module's src/test.
        getByName("test").java.setSrcDirs(listOf("../tests/core"))
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

// ---------------------------------------------------------------------------------------------
// concord (Rust) Android Core, opt-in with `android_core: concord` in build_config.yaml.
// Mirrors upstream FlClash android/core CargoBuild: `xtask dist` builds libconcord.so (+ the
// Tailscale libconcord_tsnet.so), then the jni/ glue builds libcore_jni.so against it. These names
// do not collide with the Go Core (libclash.so / libcore.so), which stays until the service calls
// are switched, so `android_core: go` (the default) leaves the Android build exactly as it was.
// Any NDK variable already in the environment wins over the derived one, so a Windows host can
// supply .exe compiler forwarders (cgo refuses .cmd) and a bindgen -resource-dir.
// ---------------------------------------------------------------------------------------------
val isWindows = System.getProperty("os.name").startsWith("Windows")

val buildConfig: Map<String, String> =
    rootProject.layout.projectDirectory.file("../build_config.yaml").asFile.let { file ->
        if (!file.isFile) {
            emptyMap()
        } else {
            file.readLines()
                .mapNotNull { Regex("""^(\w+):\s*(.*?)\s*$""").find(it)?.destructured }
                .associate { (key, value) -> key to value.trim('"', '\'') }
        }
    }

// `-Pandroid-core=concord` overrides build_config.yaml (CI test packages, local checks).
val androidCore = (rootProject.findProperty("android-core") as String?) ?: buildConfig["android_core"] ?: "go"
if (androidCore != "go" && androidCore != "concord") {
    throw GradleException("build_config.yaml android_core must be go or concord, not $androidCore")
}

// AppCore reads this to call the Go Core or concord; the callers keep the Go shapes either way.
android {
    buildFeatures {
        buildConfig = true
    }
    defaultConfig {
        buildConfigField("boolean", "CONCORD_CORE", (androidCore == "concord").toString())
    }
}

// The Go Core's JNI wrapper (libcore.so) links the hook's libclash.so; a concord build has neither.
if (androidCore == "go") {
    android {
        externalNativeBuild {
            cmake {
                path("src/main/cpp/CMakeLists.txt")
                version = "3.22.1"
            }
        }
    }
}

class CargoAbi(
    val triple: String,
    val abi: String,
    val clangPrefix: String,
)

val cargoAbiByPlatform =
    linkedMapOf(
        "android-arm" to CargoAbi("armv7-linux-androideabi", "armeabi-v7a", "armv7a-linux-androideabi"),
        "android-arm64" to CargoAbi("aarch64-linux-android", "arm64-v8a", "aarch64-linux-android"),
        "android-x64" to CargoAbi("x86_64-linux-android", "x86_64", "x86_64-linux-android"),
    )

val cargoAbis =
    (rootProject.findProperty("target-platform") as String?)
        ?.split(",")
        ?.map { cargoAbiByPlatform[it.trim()] ?: throw GradleException("No Core for Flutter target platform $it") }
        ?: cargoAbiByPlatform.values.toList()

fun toolPath(
    tool: String,
    extraDirectories: List<String>,
    missing: String,
) = providers.provider {
    val name = if (isWindows) "$tool.exe" else tool
    val searchPath = System.getenv("PATH").orEmpty().split(File.pathSeparator) + extraDirectories
    searchPath
        .filter { it.isNotEmpty() }
        .map { File(it, name) }
        .firstOrNull { it.canExecute() }
        ?.path
        ?: throw GradleException(missing)
}

val home: String = System.getProperty("user.home")

// An object, not a script function: a task class that calls a script function becomes an inner
// class, which Gradle cannot instantiate.
object Ndk {
    fun bin(ndk: File): File =
        ndk.resolve("toolchains/llvm/prebuilt").listFiles()?.firstOrNull { it.isDirectory }?.resolve("bin")
            ?: throw GradleException("The NDK at $ndk has no prebuilt toolchain")

    /** The environment value when one is set, so a host can override the derived NDK setting. */
    fun env(
        name: String,
        derived: String,
    ): String = System.getenv(name)?.ifEmpty { null } ?: derived
}

abstract class CargoBuild : DefaultTask() {
    @get:Inject
    abstract val execOperations: ExecOperations

    @get:Inject
    abstract val fileSystemOperations: FileSystemOperations

    @get:Internal
    abstract val workspace: DirectoryProperty

    @get:Internal
    abstract val glue: DirectoryProperty

    @get:Internal
    abstract val cargoExecutable: Property<String>

    @get:Internal
    abstract val goExecutable: Property<String>

    @get:Internal
    abstract val checkoutDirectory: DirectoryProperty

    /** Each entry is a triple, its ABI directory and its NDK clang prefix. */
    @get:Input
    abstract val abis: ListProperty<List<String>>

    @get:Input
    abstract val androidApi: Property<Int>

    @get:Internal
    abstract val ndkDirectory: DirectoryProperty

    @get:Input
    abstract val productName: Property<String>

    @get:OutputDirectory
    abstract val outputDirectory: DirectoryProperty

    @TaskAction
    fun build() {
        val windows = System.getProperty("os.name").startsWith("Windows")
        val ndk = ndkDirectory.get().asFile
        val bin = Ndk.bin(ndk)
        val host = bin.parentFile
        val api = androidApi.get()
        val checkout = checkoutDirectory.get().asFile.absoluteFile.normalize()
        val target = workspace.get().asFile.resolve(System.getenv("CARGO_TARGET_DIR")?.ifEmpty { null } ?: "target")
        val prefixes = pathPrefixes(rustc("-vV"), target)
        val rustflags =
            System.getenv("CARGO_ENCODED_RUSTFLAGS")?.takeIf { it.isNotEmpty() }?.split('\u001f')
                ?: System.getenv("RUSTFLAGS").orEmpty().split(Regex("\\s+")).filter { it.isNotEmpty() }
        val fileMaps = prefixes.filterNot { (from, _) -> from.any(Char::isWhitespace) }.map { (from, to) -> "-ffile-prefix-map=$from=$to" }
        val built = mutableListOf<Pair<String, List<File>>>()
        abis.get().forEach { (triple, abi, clangPrefix) ->
            val underscored = triple.replace('-', '_')
            val dist = temporaryDir.resolve("dist/$abi")
            // The Windows NDK ships the per-API clang wrappers as .cmd scripts.
            val clang = bin.resolve("$clangPrefix$api-clang" + if (windows) ".cmd" else "").path
            val clangxx = bin.resolve("$clangPrefix$api-clang++" + if (windows) ".cmd" else "").path
            val ar = bin.resolve("llvm-ar" + if (windows) ".exe" else "").path
            // boring-sys assembles its own Android CMake arguments, which recent CMake rejects at link time,
            // and it honours a toolchain file instead.
            val toolchain = temporaryDir.resolve("$abi.toolchain.cmake")
            toolchain.writeText(
                """
                set(ANDROID_ABI "$abi")
                set(ANDROID_PLATFORM "android-$api")
                include("${ndk.resolve("build/cmake/android.toolchain.cmake").path.replace('\\', '/')}")
                """.trimIndent(),
            )
            val ndkEnvironment: ExecSpec.() -> Unit = {
                // The glue builds in another directory, where a relative CARGO_TARGET_DIR would point elsewhere.
                environment("CARGO_TARGET_DIR", target.path)
                environment("ANDROID_NDK_HOME", ndk.path)
                environment("ANDROID_NDK_ROOT", ndk.path)
                environment("CC_$underscored", Ndk.env("CC_$underscored", clang))
                environment("CXX_$underscored", Ndk.env("CXX_$underscored", clangxx))
                environment("AR_$underscored", Ndk.env("AR_$underscored", ar))
                environment(
                    "CARGO_TARGET_${underscored.uppercase()}_LINKER",
                    Ndk.env("CARGO_TARGET_${underscored.uppercase()}_LINKER", clang),
                )
                environment("CMAKE_TOOLCHAIN_FILE_$underscored", toolchain.path)
                // bindgen runs the host's libclang, which does not know the NDK sysroot. bindgen splits
                // this with shlex, so the paths use forward slashes.
                environment(
                    "BINDGEN_EXTRA_CLANG_ARGS_$underscored",
                    Ndk.env(
                        "BINDGEN_EXTRA_CLANG_ARGS_$underscored",
                        "--sysroot=${host.resolve("sysroot").path.replace('\\', '/')} --target=$clangPrefix$api",
                    ),
                )
                // The APK ships no libc++_shared.so for boring-sys to load.
                environment("BORING_BSSL_RUST_CPPLIB", "c++_static")
                environment("CONCORD_PRODUCT_NAME", productName.get())
            }
            execOperations.exec {
                ndkEnvironment()
                environment("GO", Ndk.env("GO", goExecutable.get()))
                workingDir(workspace)
                commandLine(
                    cargoExecutable.get(), "run", "--locked", "--target", "host-tuple", "-p", "xtask", "--",
                    "dist", "--target", triple, "--out", dist.path, "--remap", "${checkout.path}=.",
                )
            }
            execOperations.exec {
                ndkEnvironment()
                environment("CONCORD_LIB_DIR", dist.path)
                environment(
                    "CARGO_ENCODED_RUSTFLAGS",
                    (rustflags + prefixes.map { (from, to) -> "--remap-path-prefix=$from=$to" }).joinToString("\u001f"),
                )
                listOf("CFLAGS", "CXXFLAGS").map { "${it}_$underscored" }.forEach { name ->
                    environment(name, (listOfNotNull(System.getenv(name)) + fileMaps + "-DNDEBUG").joinToString(" "))
                }
                workingDir(glue)
                commandLine(cargoExecutable.get(), "build", "--release", "--locked", "--target", triple)
            }
            val manifest = JsonSlurper().parse(dist.resolve("dist.json")) as Map<*, *>
            val published = listOf("core", "tsnet").map { dist.resolve((manifest[it] as Map<*, *>)["file"] as String) }
            built += abi to published + target.resolve("$triple/release/libcore_jni.so")
        }
        // Only this run's ABIs, and only their named files, so nothing from an earlier selection stays;
        // copyTo fails on a missing source where a copy spec would skip it.
        val out = outputDirectory.get().asFile
        fileSystemOperations.delete { delete(out) }
        built.forEach { (abi, files) -> files.forEach { it.copyTo(out.resolve("$abi/${it.name}"), overwrite = true) } }
    }

    private fun rustc(vararg args: String): String {
        val cargo = File(cargoExecutable.get())
        val out = ByteArrayOutputStream()
        execOperations.exec {
            workingDir(workspace)
            commandLine(cargo.resolveSibling(cargo.name.replace("cargo", "rustc")).path, *args)
            standardOutput = out
        }
        return out.toString().trim()
    }

    // Mirrors upstream plugins/setup/setup_hooks/lib/src/path_remap.dart.
    private fun pathPrefixes(
        verbose: String,
        target: File,
    ): List<Pair<String, String>> {
        val commit = Regex("^commit-hash: (\\S+)$", RegexOption.MULTILINE).find(verbose)?.groupValues?.get(1) ?: "unknown"
        val home = System.getenv("HOME") ?: System.getenv("USERPROFILE")
        val cargoHome = System.getenv("CARGO_HOME") ?: home?.let { "$it/.cargo" }
        return listOfNotNull(
            home?.let { File(it) to "~" },
            checkoutDirectory.get().asFile to ".",
            target to "/target",
            cargoHome?.let { File(it) to "/cargo" },
            File(rustc("--print", "sysroot")).resolve("lib/rustlib/src/rust") to "/rustc/$commit",
        ).flatMap { (directory, placeholder) ->
            listOf(directory.absoluteFile.normalize(), directory.canonicalFile).distinct().map { it.path to placeholder }
        }
    }
}

if (androidCore == "concord") {
    val cargoExecutablePath =
        toolPath(
            "cargo",
            listOf("$home/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin"),
            "The concord Android Core is built with cargo, which needs Rust on PATH",
        )
    val goExecutablePath =
        toolPath(
            "go",
            listOf("/opt/homebrew/bin", "/usr/local/go/bin", "/usr/local/bin"),
            "The Tailscale library in the concord Android Core is built with Go, which needs Go on PATH",
        )
    val concordWorkspace =
        rootProject.layout.projectDirectory.dir("..").asFile.resolve(buildConfig["concord_dir"] ?: "concord")

    val cargoCore =
        tasks.register<CargoBuild>("cargoCore") {
            outputs.upToDateWhen { false }
            workspace.set(concordWorkspace)
            glue.set(layout.projectDirectory.dir("jni"))
            checkoutDirectory.set(rootProject.layout.projectDirectory.dir(".."))
            cargoExecutable.set(cargoExecutablePath)
            goExecutable.set(goExecutablePath)
            abis.set(cargoAbis.map { listOf(it.triple, it.abi, it.clangPrefix) })
            // concord needs getifaddrs, which bionic has from API 24; the app keeps its own minSdk.
            androidApi.set(maxOf(24, libs.versions.minSdk.get().toInt()))
            ndkDirectory.set(androidComponents.sdkComponents.ndkDirectory)
            productName.set(buildConfig["product_name"] ?: "FlClash")
            outputDirectory.set(layout.buildDirectory.dir("cargo/jniLibs"))
        }

    androidComponents {
        onVariants { variant ->
            variant.sources.jniLibs?.addGeneratedSourceDirectory(cargoCore, CargoBuild::outputDirectory)
        }
    }
}

dependencies {
    implementation(libs.annotation.jvm)
    implementation(libs.gson)
    testImplementation(libs.junit)
}

// Why prefix matching and mustRunAfter: .agents/architecture.md, "Android Native Task Ordering".
val nativeTaskPattern =
    Regex("^(configureCMake|buildCMake|externalNativeBuild|merge.*(NativeLibs|JniLibFolders)|copy.*JniLibs)")
val flutterCompileTasks =
    rootProject.project(":app").tasks.matching { it.name.startsWith("compileFlutterBuild") }

tasks.matching { nativeTaskPattern.containsMatchIn(it.name) }.configureEach {
    mustRunAfter(flutterCompileTasks)
}

gradle.taskGraph.whenReady {
    if (androidCore != "go") {
        return@whenReady
    }
    val nativeTask =
        allTasks.firstOrNull {
            it.path.startsWith("${project.path}:") && nativeTaskPattern.containsMatchIn(it.name)
        }
    if (nativeTask == null || allTasks.any { it.path.startsWith(":app:compileFlutterBuild") }) {
        return@whenReady
    }
    val missing =
        coreAbis
            .flatMap {
                listOf(file("src/main/jniLibs/$it/libclash.so"), file("src/main/cpp/includes/$it/libclash.h"))
            }.filterNot { it.isFile }
    if (missing.isNotEmpty()) {
        throw GradleException(
            "${nativeTask.name} consumes Core artifacts that the setup build hook writes into src/main, " +
                "and these are absent: ${missing.joinToString { it.relativeTo(projectDir).path }}. " +
                "Run `dart setup.dart android` once, or build through :app so the hook runs first.",
        )
    }
    logger.warn(
        ":core: ${nativeTask.name} is running without an :app Flutter compile task, " +
            "so the Core artifacts under src/main are whatever the last hook run left behind",
    )
}
