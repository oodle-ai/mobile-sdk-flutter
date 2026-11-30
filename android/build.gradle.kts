group = "ai.oodle.rum"
version = "1.0-SNAPSHOT"

buildscript {
    val kotlinVersion = "2.4.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:9.3.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

// No Kotlin plugin here, as in Flutter's plugin template: AGP 9 compiles
// Kotlin itself, and the Flutter Gradle plugin applies the Kotlin plugin
// to each plugin project when the app turns that off.

android {
    namespace = "ai.oodle.rum"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
        getByName("test") {
            java.srcDirs("src/test/kotlin")
        }
    }

    defaultConfig {
        // The same minimum as the React Native SDK. Process start time
        // (Process.getStartElapsedRealtime) needs API 24.
        minSdk = 24
        // R8 in the app must keep the plugin class that Flutter registers.
        consumerProguardFiles("consumer-rules.pro")
    }

    testOptions {
        unitTests {
            all {
                it.useJUnitPlatform()

                it.outputs.upToDateWhen { false }

                it.testLogging {
                    events("passed", "skipped", "failed", "standardOut", "standardError")
                    showStandardStreams = true
                }
            }
        }
    }
}

// The JVM target of Kotlin must be the same as the Java target, or AGP
// stops the build. This form works with the Kotlin of AGP 9 and with the
// Kotlin plugin that Flutter applies.
tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile>().configureEach {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    testImplementation("org.jetbrains.kotlin:kotlin-test")
    // The org.json classes in android.jar are stubs on the JVM. The tests
    // use the real ones.
    testImplementation("org.json:json:20240303")
}
