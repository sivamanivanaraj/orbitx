import java.io.File
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
}

val sharedSigningPropertiesFile = rootProject.file("../../android/key.properties")
val sharedSigningProperties = Properties()
if (sharedSigningPropertiesFile.isFile) {
    FileInputStream(sharedSigningPropertiesFile).use(sharedSigningProperties::load)
}
val orbitxAndroidApp = rootProject.file("../../android/app")
val generatedCobraAssets = rootProject.layout.buildDirectory.dir("generated/cobra-assets")

val configuredSdk = sequenceOf(
    System.getenv("ANDROID_SDK_ROOT"),
    System.getenv("ANDROID_HOME"),
).filterNotNull().map(::File).firstOrNull { it.isDirectory }
val androidLocalProperties = Properties().apply {
    val localFile = rootProject.file("../../android/local.properties")
    if (localFile.isFile) FileInputStream(localFile).use(::load)
}
val sdkRoot = configuredSdk
    ?: androidLocalProperties.getProperty("sdk.dir")?.let(::File)
    ?: error("Set ANDROID_SDK_ROOT or ANDROID_HOME to build Cobra API.")
val ndkRoot = File(sdkRoot, "ndk").listFiles()
    ?.filter { it.isDirectory }
    ?.maxByOrNull { it.name }
    ?: error("Install the Android NDK to build the ARMv7 TTS client.")
val operatingSystem = System.getProperty("os.name").lowercase()
val ndkHost = when {
    operatingSystem.contains("windows") -> "windows-x86_64"
    operatingSystem.contains("mac") ->
        if (System.getProperty("os.arch").contains("aarch64")) "darwin-arm64" else "darwin-x86_64"
    else -> "linux-x86_64"
}
val armv7Clang = File(
    ndkRoot,
    "toolchains/llvm/prebuilt/$ndkHost/bin/armv7a-linux-androideabi28-clang" +
        if (ndkHost.startsWith("windows")) ".cmd" else "",
)

android {
    namespace = "com.shiva2232.orbitx.cobraapi"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.shiva2232.orbitx.cobraapi"
        minSdk = 21
        targetSdk = 28
        versionCode = 1
        versionName = "1.0.0"
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
    }

    signingConfigs {
        create("orbitxRelease") {
            if (sharedSigningPropertiesFile.isFile) {
                keyAlias = sharedSigningProperties["keyAlias"] as String
                keyPassword = sharedSigningProperties["keyPassword"] as String
                storePassword = sharedSigningProperties["storePassword"] as String
                val storePath = sharedSigningProperties["storeFile"] as String
                storeFile = File(orbitxAndroidApp, storePath)
            }
        }
    }

    buildTypes {
        getByName("release") {
            if (sharedSigningPropertiesFile.isFile) {
                signingConfig = signingConfigs.getByName("orbitxRelease")
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets.getByName("main").assets.directories.add(
        generatedCobraAssets.get().asFile.absolutePath,
    )
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

fun registerTtsClientBuild(taskName: String, architecture: String, goArm: String? = null) =
    tasks.register<org.gradle.api.tasks.Exec>(taskName) {
        val binary = generatedCobraAssets.get().file("bin/$architecture/tts").asFile
        workingDir = rootProject.file("../../tts")
        doFirst { binary.parentFile.mkdirs() }
        environment("GOOS", "android")
        environment("GOARCH", if (architecture == "arm64-v8a") "arm64" else "arm")
        environment("CGO_ENABLED", if (goArm == null) "0" else "1")
        if (goArm != null) {
            environment("GOARM", goArm)
            environment("CC", armv7Clang.absolutePath)
        }
        commandLine(
            "go",
            "build",
            "-trimpath",
            "-ldflags=-s -w",
            "-o",
            binary.absolutePath,
            ".",
        )
    }

val buildTtsArm64 = registerTtsClientBuild("buildCobraTtsArm64", "arm64-v8a")
val buildTtsArmv7 = registerTtsClientBuild("buildCobraTtsArmv7", "armeabi-v7a", "7")

tasks.named("preBuild") {
    dependsOn(buildTtsArm64, buildTtsArmv7)
}
