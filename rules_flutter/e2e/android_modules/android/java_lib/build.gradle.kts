plugins {
    id("com.android.library")
}

android {
    namespace = "dev.rdf.javalib"
    compileSdk = 36

    defaultConfig {
        minSdk = 24
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

repositories {
    // The vendor's AAR is a flat file; pin.init.gradle gives it a coordinate for the pin run.
    flatDir { dirs("libs") }
}

dependencies {
    implementation(mapOf("name" to "vendor", "ext" to "aar"))
    implementation("com.google.dagger:dagger:2.60.1")
    annotationProcessor("com.google.dagger:dagger-compiler:2.60.1")
}
