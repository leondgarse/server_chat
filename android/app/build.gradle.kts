import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keyPropertiesFile = rootProject.file("key.properties")
val keyProperties = Properties()
if (keyPropertiesFile.exists()) {
    keyProperties.load(FileInputStream(keyPropertiesFile))
}
val releaseStoreFile = (keyProperties["storeFile"] as? String)?.let { file(it) }
val hasReleaseKeystore = releaseStoreFile != null && releaseStoreFile.exists()

android {
    namespace = "com.mobilecoder.server_chat"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.mobilecoder.server_chat"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keyProperties["keyAlias"] as String
                keyPassword = keyProperties["keyPassword"] as String
                storeFile = releaseStoreFile
                storePassword = keyProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        // Debug builds install next to the Play version (different signing
        // key, so they can't replace it): com.mobilecoder.server_chat.dev
        debug {
            applicationIdSuffix = ".dev"
        }
        // No debug-key fallback: Play rejects a debug-signed bundle with a
        // confusing error, so a release build without the upload key fails.
        release {
            if (hasReleaseKeystore) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }
}

gradle.taskGraph.whenReady {
    val releaseTask = allTasks.any {
        it.project == project && it.name.contains("Release") &&
            (it.name.startsWith("bundle") || it.name.startsWith("assemble"))
    }
    if (releaseTask && !hasReleaseKeystore) {
        throw GradleException(
            "Release build needs the upload key: android/key.properties " +
                "storeFile=${keyProperties["storeFile"]} was not found"
        )
    }
}

flutter {
    source = "../.."
}
