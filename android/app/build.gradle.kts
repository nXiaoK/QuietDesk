plugins {
    id("com.android.application")
}

android {
    namespace = "local.quietdesk.mobile"
    compileSdk = 36

    defaultConfig {
        applicationId = "local.quietdesk.mobile"
        minSdk = 29
        targetSdk = 35
        versionCode = 25
        versionName = "0.7.3"
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
