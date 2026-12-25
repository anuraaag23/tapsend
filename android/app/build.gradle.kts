import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "com.tapsend.app"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.tapsend.app"
        minSdk = 24
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            val resolvedKeyAlias = keystoreProperties.getProperty("keyAlias") ?: System.getenv("TAPSEND_KEY_ALIAS")
            val resolvedKeyPassword = keystoreProperties.getProperty("keyPassword") ?: System.getenv("TAPSEND_KEY_PASSWORD")
            val resolvedStoreFile = keystoreProperties.getProperty("storeFile") ?: System.getenv("TAPSEND_KEYSTORE_PATH")
            val resolvedStorePassword = keystoreProperties.getProperty("storePassword") ?: System.getenv("TAPSEND_KEYSTORE_PASSWORD")
            if (!resolvedKeyAlias.isNullOrBlank() &&
                !resolvedKeyPassword.isNullOrBlank() &&
                !resolvedStoreFile.isNullOrBlank() &&
                !resolvedStorePassword.isNullOrBlank()
            ) {
                keyAlias = resolvedKeyAlias
                keyPassword = resolvedKeyPassword
                storeFile = file(resolvedStoreFile)
                storePassword = resolvedStorePassword
            }
            enableV2Signing = true
            enableV3Signing = true
            enableV4Signing = true
        }
    }

    buildTypes {
        release {
            val releaseSigning = signingConfigs.getByName("release")
            if (releaseSigning.storeFile != null && releaseSigning.storeFile!!.exists()) {
                signingConfig = releaseSigning
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.core:core-ktx:1.15.0")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
