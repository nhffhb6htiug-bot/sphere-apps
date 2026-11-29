plugins { id("com.android.application") }

android {
    namespace = "com.syahifilms.sphere.twa"
    compileSdk = 36
    defaultConfig {
        applicationId = "com.syahifilms.sphere"
        minSdk = 26
        targetSdk = 36
        versionCode = 31
        versionName = "2.3.1"
    }
    buildTypes {
        debug {
            applicationIdSuffix = ".twa.preview"
            versionNameSuffix = "-preview"
            resValue("string", "app_name", "Sphere TWA Preview")
        }
        release {
            isMinifyEnabled = false
            resValue("string", "app_name", "Sphere")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
dependencies {
    implementation("com.google.androidbrowserhelper:androidbrowserhelper:2.7.3")
}
