plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.anysend.anysend_client"
    compileSdk = 37 // flutter_local_notifications 23.x / androidx.core 1.19 需要 API 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // flutter_local_notifications 要求开启 core library desugaring
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.anysend.anysend_client"
        multiDexEnabled = true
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
    }

    signingConfigs {
        create("anysendRelease") {
            // CI 通过环境变量注入正式签名（keystore 不入库，见 build-client-android.yml）
            val ksPath = System.getenv("ANDROID_KEYSTORE_PATH")
            val ksPass = System.getenv("ANDROID_KEYSTORE_PASSWORD")
            val kAlias = System.getenv("ANDROID_KEY_ALIAS")
            val kPass = System.getenv("ANDROID_KEY_PASSWORD")
            if (ksPath != null && ksPass != null && kAlias != null && kPass != null) {
                storeFile = file(ksPath)
                storePassword = ksPass
                keyAlias = kAlias
                keyPassword = kPass
            }
        }
    }

    buildTypes {
        release {
            // 有正式签名时使用正式 keystore，否则退回 debug 签名（本地开发）
            signingConfig =
                if (signingConfigs.getByName("anysendRelease").storeFile != null)
                    signingConfigs.getByName("anysendRelease")
                else
                    signingConfigs.getByName("debug")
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

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    // 自动更新：MainActivity 用 androidx FileProvider 暴露下载目录
    implementation("androidx.core:core:1.13.1")
}
