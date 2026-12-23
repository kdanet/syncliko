plugins {
    alias(libs.plugins.kotlin.jvm)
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
    api(project(":core:protocol"))
    api(libs.kotlinx.coroutines.core)
    testImplementation(libs.kotlin.test)
    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.bouncycastle.pkix)
}

tasks.test {
    // Optional interop test against a running Mac app / syncliko-probe: pass the invite URL.
    System.getenv("SYNCLIKO_INVITE")?.let { systemProperty("syncliko.invite", it) }
    System.getenv("SYNCLIKO_HOST")?.let { systemProperty("syncliko.host", it) }
    testLogging { events("passed", "failed", "skipped"); showStandardStreams = true }
}
