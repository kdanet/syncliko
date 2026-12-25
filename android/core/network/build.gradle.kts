plugins {
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.kotlin.serialization)
}

// Compiled against the JDK 9 API, although nothing here runs on one. Android 12 lacks later additions such as
// URLDecoder.decode(String, Charset) and InputStream.readNBytes(int): they'd compile, pass the tests on this machine and
// crash on the phone, and Android lint doesn't look into plain JVM modules.
java {
    sourceCompatibility = JavaVersion.VERSION_1_9
    targetCompatibility = JavaVersion.VERSION_1_9
}
kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_9)
        freeCompilerArgs.add("-Xjdk-release=9")
    }
}

dependencies {
    // Only for the frames, which are the same as in v1.
    implementation(project(":core:protocol"))
    api(libs.kotlinx.serialization.json)
    api(libs.kotlinx.coroutines.core)
    testImplementation(libs.kotlin.test)
    testImplementation(libs.junit)
}

tasks.test {
    // Shared vectors live at the repository root.
    val vectors = rootProject.file("../protocol/network-vectors.json")
    inputs.file(vectors)
    systemProperty("syncliko.vectors", vectors.absolutePath)
    // The reference implementation, for the interop tests. They are skipped if it isn't built.
    systemProperty("syncliko.reference", System.getenv("SYNCLIKO_REFERENCE") ?: rootProject.file("../linux/target/debug/syncliko").absolutePath)
    testLogging { events("passed", "failed", "skipped"); exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL }
}
