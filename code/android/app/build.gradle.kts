import java.util.Properties
import java.util.concurrent.Callable

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// The repo-root VERSION is Syncr's one version; scripts/version.sh holds the same formula.
val syncrVersion = rootProject.file("../../VERSION").readText().trim()
val syncrVersionCode = run {
    val match = Regex("""(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})""").matchEntire(syncrVersion)
    requireNotNull(match) { "VERSION must be MAJOR.MINOR.PATCH, each below 1000, found '$syncrVersion'" }
    val (major, minor, patch) = match.destructured.toList().map { it.toInt() }
    (major * 1_000_000 + minor * 1_000 + patch).also { require(it >= 1) { "VERSION 0.0.0 cannot ship" } }
}

// Release signing: the keystore from CI secrets (SYNCR_KEYSTORE, SYNCR_KEYSTORE_PASSWORD) or ~/.syncr-release/release.properties.
// With neither, the release APK is built unsigned. Every update must be signed with this same key.
val releaseSigning = Properties().apply {
    val local = File(System.getProperty("user.home"), ".syncr-release/release.properties")
    if (local.isFile) local.inputStream().use(::load)
    System.getenv("SYNCR_KEYSTORE")?.let { setProperty("storeFile", it) }
    System.getenv("SYNCR_KEYSTORE_PASSWORD")?.let { setProperty("storePassword", it); setProperty("keyPassword", it) }
}

android {
    namespace = "dev.syncr.prototype"
    compileSdk = 36

    defaultConfig {
        applicationId = "dev.syncr.prototype"
        minSdk = 26
        targetSdk = 36
        versionCode = syncrVersionCode
        versionName = syncrVersion
        ndk { abiFilters += "arm64-v8a" }
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
    sourceSets["main"].java.srcDir("../../core/generated/kotlin")
    sourceSets["main"].jniLibs.srcDir("../../core/generated/jniLibs")
    // The host runners behind `linkProbe` (the probe, the joined test, the fault table) and what they share with the link tests
    // (the phone driver, the fault path): a source root of their own, so `src/test` holds only tests and their fakes. The unit
    // test compilation builds it, because the tests run the probe and use the fault path.
    sourceSets["test"].java.srcDir("src/linkProbe/java")
    packaging { jniLibs.useLegacyPackaging = false }
    signingConfigs {
        releaseSigning.getProperty("storeFile")?.let { path ->
            create("release") {
                storeFile = file(path)
                storePassword = releaseSigning.getProperty("storePassword")
                keyAlias = releaseSigning.getProperty("keyAlias", "syncr")
                keyPassword = releaseSigning.getProperty("keyPassword")
            }
        }
    }
    buildTypes {
        release { signingConfig = signingConfigs.findByName("release") }
    }
}

// The public app has its own ID, so a phone can hold it beside the debug build (dev.syncr.prototype), each with its own notes.
androidComponents {
    onVariants(selector().withBuildType("release")) { it.applicationId.set("dev.syncr.app") }
}

dependencies {
    implementation("androidx.core:core-ktx:1.17.0")
    implementation("androidx.activity:activity-compose:1.11.0")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.9.4")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.4")
    implementation(platform("androidx.compose:compose-bom:2025.10.01"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")
    implementation("androidx.ink:ink-brush:1.0.0")
    implementation("androidx.ink:ink-strokes:1.0.0")
    implementation("androidx.ink:ink-geometry:1.0.0") // already resolved transitively; named here for the pad's outline reads
    implementation("androidx.ink:ink-rendering:1.0.0")
    implementation("androidx.ink:ink-authoring:1.0.0")
    // Pen-motion prediction for the wet layer only (never stored). Pinned exactly; 1.0.1 is the latest stable.
    implementation("androidx.input:input-motionprediction:1.0.1")
    implementation("net.java.dev.jna:jna:5.17.0@aar")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.nimbusds:nimbus-jose-jwt:10.5")
    testImplementation("org.json:json:20250517")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.10.2")
    testImplementation("net.java.dev.jna:jna:5.17.0")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
    androidTestImplementation("androidx.test.espresso:espresso-core:3.7.0")
    androidTestImplementation(platform("androidx.compose:compose-bom:2025.10.01"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    debugImplementation("androidx.compose.ui:ui-test-manifest")
}

// The link's codec and limits live in the core, so every link test loads the host core library (built by
// core/scripts/generate-bindings.sh); no test needs a device. The host-only integration tests stay opt-in.
tasks.withType<Test>().configureEach {
    systemProperty("jna.library.path", rootProject.file("../core/generated/host").absolutePath)
    if (providers.gradleProperty("syncrNativeHost").orNull != "true") {
        exclude("**/HostCoreIntegrationTest.class", "**/*HostTest.class")
    }
}

// The Mac-link probe: the phone side of the link as a plain JVM process (src/linkProbe/.../link/Probe.kt), for testing against the
// real Mac app without a phone. Needs the host core library. Stdin reaches it, so the pairing code can be typed:
//   ./gradlew -q --console=plain :app:linkProbe --args="127.0.0.1:5050 --code 1234"
tasks.register<JavaExec>("linkProbe") {
    group = "verification"
    description = "Runs the phone's Mac-link client as a host JVM process against host:port (see README)."
    val unitTests = tasks.named<Test>("testDebugUnitTest")
    classpath = files(unitTests.map { it.classpath })
    // The classpath is the unit tests' (the app's classes packed as a jar, and the compiled tests with `src/linkProbe`). Callers skip the test task itself
    // (`-x :app:testDebugUnitTest`), which also skipped the tasks that build that classpath, so after a branch switch the probe ran
    // old classes (NoClassDefFoundError). Everything the test task needs first is needed here, without running the tests.
    dependsOn(Callable { unitTests.get().taskDependencies })
    mainClass.set("dev.syncr.prototype.link.ProbeMainKt")
    systemProperty("jna.library.path", rootProject.file("../core/generated/host").absolutePath)
    workingDir = projectDir
    standardInput = System.`in`
}
