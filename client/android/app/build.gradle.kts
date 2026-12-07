import com.flutter.gradle.FlutterPluginConstants
import com.android.build.api.artifact.SingleArtifact
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "ai.bb.bb_mobile"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "ai.bb.bb_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Flutter's non-split default keeps all supported ABIs, even if it
        // compiles the app for a subset. Match the AAR libraries to that subset.
        val targetPlatforms = providers.gradleProperty("target-platform").orNull
        if (targetPlatforms != null &&
            !providers.gradleProperty("split-per-abi").orNull.toBoolean() &&
            !providers.gradleProperty("disable-abi-filtering").orNull.toBoolean()
        ) {
            ndk {
                abiFilters.clear()
                abiFilters.addAll(targetPlatforms.split(",").map {
                    FlutterPluginConstants.PLATFORM_ARCH_MAP.getValue(it)
                })
            }
        }
    }

    packaging {
        jniLibs {
            // fvp 只在 Linux / Windows 桌面负责内嵌播放；Android 走官方
            // video_player（ExoPlayer），没有任何调用路径会碰这几个 so。
            // FvpPlugin 的 static 块 catch 了 UnsatisfiedLinkError，缺失时只
            // 打一条 Log.w，不影响启动。libc++_shared.so 保留：它可能被其它
            // 原生依赖复用。
            excludes += listOf(
                "lib/**/libffmpeg.so",
                "lib/**/libmdk.so",
                "lib/**/libass.so",
                "lib/**/libfvp.so",
            )
        }
    }

    signingConfigs {
        getByName("debug") {
            // The sandbox home is read-only; use a checked-in public debug key.
            storeFile = rootProject.file("debug.keystore")
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// Compile the production installer against narrow Android-contract doubles.
// Reuse the pinned Gradle distribution's Kotlin compiler: no test dependency
// download, Android emulator, or extra CI job. Doubles never enter the APK.
val updaterTestJar = layout.buildDirectory.file("updater-test/probe.jar")
val gradleKotlinLib = fileTree("${gradle.gradleHomeDir}/lib") { include("*.jar") }
val gradleKotlinStdlib = fileTree("${gradle.gradleHomeDir}/lib") { include("kotlin-stdlib-*.jar") }
val updaterTestSources = files(
    file("src/main/kotlin/ai/bb/bb_mobile/UpdateInstaller.kt"),
    file("src/main/kotlin/ai/bb/bb_mobile/NotificationProbeSession.kt"),
    fileTree("../updater_test") { include("*.kt") },
)
val compileUpdateInstallerTest by tasks.registering(JavaExec::class) {
    classpath = gradleKotlinLib
    mainClass.set("org.jetbrains.kotlin.cli.jvm.K2JVMCompiler")
    inputs.files(updaterTestSources)
    outputs.file(updaterTestJar)
    doFirst { updaterTestJar.get().asFile.parentFile.mkdirs() }
    args("-no-stdlib", "-no-reflect", "-classpath", gradleKotlinStdlib.asPath,
        "-d", updaterTestJar.get().asFile.absolutePath)
    args(updaterTestSources.files.sortedBy { it.path }.map { it.absolutePath })
}
val testUpdateInstaller by tasks.registering(JavaExec::class) {
    dependsOn(compileUpdateInstallerTest)
    classpath = files(updaterTestJar, gradleKotlinStdlib)
    mainClass.set("ai.bb.bb_mobile.ProbeKt")
}
val testNotificationProbe by tasks.registering(JavaExec::class) {
    dependsOn(compileUpdateInstallerTest)
    classpath = files(updaterTestJar, gradleKotlinStdlib)
    mainClass.set("ai.bb.bb_mobile.NotificationProbeTestKt")
}
tasks.named("check") { dependsOn(testUpdateInstaller, testNotificationProbe) }

androidComponents.onVariants(androidComponents.selector().withBuildType("release")) { variant ->
    val manifest = variant.artifacts.get(SingleArtifact.MERGED_MANIFEST)
    val configuredCompileSdk = android.compileSdk
    tasks.register("verifyNotificationProbeManifest") {
        inputs.property("compileSdk", configuredCompileSdk)
        inputs.file(manifest)
        doLast {
            val androidNs = "http://schemas.android.com/apk/res/android"
            val xml = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
                .newDocumentBuilder().parse(manifest.get().asFile)
            fun elements(tag: String) = xml.getElementsByTagName(tag).let { nodes ->
                List(nodes.length) { nodes.item(it) as Element }
            }
            fun Element.attr(name: String) = getAttributeNS(androidNs, name)
            val sdk = elements("uses-sdk").single()
            check(sdk.attr("minSdkVersion") == "24" && sdk.attr("targetSdkVersion") == "36")
            check(configuredCompileSdk == 36)
            val permissions = elements("uses-permission").map { it.attr("name") }.toSet()
            val required = listOf(
                "FOREGROUND_SERVICE", "FOREGROUND_SERVICE_SPECIAL_USE", "POST_NOTIFICATIONS",
                "USE_FULL_SCREEN_INTENT", "VIBRATE", "WAKE_LOCK",
            )
            check(required.all { "android.permission.$it" in permissions })
            val service = elements("service").single {
                it.attr("name") == "ai.bb.bb_mobile.BbNotificationService"
            }
            check(service.attr("exported") == "false" && service.attr("foregroundServiceType") == "specialUse")
            check(elements("property").any {
                it.parentNode == service &&
                    it.attr("name") == "android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE" &&
                    it.attr("value").isNotBlank()
            })
            val mainActivity = elements("activity").single {
                it.attr("name") == "ai.bb.bb_mobile.MainActivity"
            }
            check(elements("meta-data").any {
                it.parentNode == mainActivity &&
                    it.attr("name") == "flutter_deeplinking_enabled" &&
                    it.attr("value") == "false"
            })
            println("PASS merged Android release manifest: SDK 24/36/36, specialUse, permissions and authenticated activation")
        }
    }
}
