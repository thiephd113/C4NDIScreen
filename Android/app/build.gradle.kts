plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

// Thư mục NDI SDK for Android (workflow giải nén vào đây). Có thể ghi đè bằng -PndiSdkDir=...
val ndiSdkDir: String = (project.findProperty("ndiSdkDir") as String?)
    ?: rootProject.file("ndi-sdk").absolutePath

android {
    namespace = "vn.c4studio.ndiscreen"
    compileSdk = 35
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "vn.c4studio.ndiscreen"
        minSdk = 26
        targetSdk = 35
        versionCode = (project.findProperty("versionCode") as String?)?.toInt() ?: 1
        versionName = (project.findProperty("versionName") as String?) ?: "1.0"
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                arguments += listOf("-DNDI_SDK_DIR=$ndiSdkDir", "-DANDROID_STL=c++_shared")
            }
        }
    }

    signingConfigs {
        create("release") {
            val ks = System.getenv("C4_KEYSTORE_FILE")
            if (ks != null && file(ks).exists()) {
                storeFile = file(ks)
                storePassword = System.getenv("C4_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("C4_KEY_ALIAS")
                keyPassword = System.getenv("C4_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            val ks = System.getenv("C4_KEYSTORE_FILE")
            signingConfig = if (ks != null && file(ks).exists()) signingConfigs.getByName("release")
                            else signingConfigs.getByName("debug")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.google.android.material:material:1.12.0")
}
