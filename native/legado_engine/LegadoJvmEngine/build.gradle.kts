import java.io.File
import java.util.zip.ZipFile

plugins {
    kotlin("jvm") version "2.1.20"
}

repositories {
    maven("https://maven.aliyun.com/repository/public")
    maven("https://maven.aliyun.com/repository/google")
    mavenCentral()
    google()
    maven("https://jitpack.io")
}

sourceSets {
    main {
        java.srcDirs(
            "src/aosp-vendored/java",
            "src/android-runtime/java",
            "src/legado-core/java",
            "src/engine/java"
        )
        kotlin.srcDirs(
            "src/android-runtime/kotlin",
            "src/legado-core/kotlin",
            "src/engine/kotlin"
        )
        resources.srcDirs(
            "src/main/resources",
            "src/aosp-vendored/resources"
        )
    }
    test {
        java.srcDirs("src/test/java")
        kotlin.srcDirs("src/test/kotlin")
    }
}

dependencies {
    implementation("org.jetbrains.kotlin:kotlin-stdlib")
    implementation("org.jetbrains.kotlin:kotlin-reflect")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")

    // Official Google AndroidX JVM artifacts (eliminates hand-written annotations & duplicate LruCache)
    implementation("androidx.annotation:annotation-jvm:1.9.1")
    implementation("androidx.collection:collection-jvm:1.4.5")

    // Exact upstream Legado versions (ZERO patching, official Maven Central JARs!)
    implementation("org.mozilla:rhino:1.8.1")
    implementation("org.jsoup:jsoup:1.16.2")
    implementation("cn.wanghaomiao:JsoupXpath:2.5.3")
    implementation("com.jayway.jsonpath:json-path:2.10.0")
    implementation("com.google.code.gson:gson:2.13.2")
    implementation("cn.hutool:hutool-crypto:5.8.22")
    implementation("com.squareup.okhttp3:okhttp:5.3.2")
    implementation("org.apache.commons:commons-text:1.13.1")
    implementation("org.bouncycastle:bcprov-jdk18on:1.78.1")
    implementation("org.tukaani:xz:1.9")
    implementation("com.google.protobuf:protobuf-javalite:4.26.1")
    implementation("com.github.liuyueyi.quick-chinese-transfer:quick-transfer-core:0.2.17")
    implementation("org.json:json:20240303")
    implementation("org.brotli:dec:0.1.2")
    implementation("org.apache.commons:commons-compress:1.27.1")
    implementation("com.github.junrar:junrar:7.5.5")
    implementation("org.slf4j:slf4j-nop:2.0.16")

    testImplementation("junit:junit:4.13.2")
}

kotlin {
    jvmToolchain(21)
    compilerOptions {
        freeCompilerArgs.addAll(
            "-Xjvm-default=all",
            "-Xwhen-guards",
            "-Xskip-prerelease-check"
        )
    }
}

tasks.withType<ProcessResources> {
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
}

tasks.withType<Test> {
    useJUnit()
    jvmArgs(
        "--add-opens=java.base/java.time=ALL-UNNAMED",
        "--add-opens=java.base/java.lang=ALL-UNNAMED",
        "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED",
        "--add-opens=java.base/java.util=ALL-UNNAMED",
        "--add-opens=java.base/java.net=ALL-UNNAMED",
        "--add-opens=java.base/java.io=ALL-UNNAMED",
        "--add-opens=java.base/java.nio=ALL-UNNAMED",
        "--add-opens=java.base/java.security=ALL-UNNAMED",
        "--add-opens=java.base/java.text=ALL-UNNAMED",
        "--add-opens=java.base/java.math=ALL-UNNAMED"
    )
    testLogging {
        events("passed", "skipped", "failed")
        showStandardStreams = true
    }
}

val mergeServiceFilesDir = layout.buildDirectory.dir("merged-services")

val mergeServices by tasks.registering {
    dependsOn(tasks.named("classes"), configurations.runtimeClasspath)
    outputs.dir(mergeServiceFilesDir)
    doLast {
        val outRoot = mergeServiceFilesDir.get().asFile
        outRoot.deleteRecursively()
        val services = linkedMapOf<String, LinkedHashSet<String>>()

        fun collectFromFile(relPath: String, content: String) {
            if (!relPath.startsWith("META-INF/services/") || relPath.endsWith("/")) return
            val bucket = services.getOrPut(relPath) { linkedSetOf() }
            content.lineSequence()
                .map { it.substringBefore('#').trim() }
                .filter { it.isNotEmpty() }
                .forEach { bucket.add(it) }
        }

        // Collect from project main resources/classes first
        sourceSets.main.get().output.files.filter { it.exists() }.forEach { root ->
            root.walkTopDown().filter { it.isFile }.forEach { f ->
                val rel = f.relativeTo(root).path.replace('\\', '/')
                if (rel.startsWith("META-INF/services/")) {
                    collectFromFile(rel, f.readText(Charsets.UTF_8))
                }
            }
        }
        // Collect from runtime JARs
        configurations.runtimeClasspath.get()
            .filter { it.isFile && it.name.endsWith(".jar") }
            .forEach { jarFile ->
                ZipFile(jarFile).use { zf ->
                    val entries = zf.entries()
                    while (entries.hasMoreElements()) {
                        val entry = entries.nextElement()
                        if (!entry.isDirectory && entry.name.startsWith("META-INF/services/")) {
                            val text = zf.getInputStream(entry).bufferedReader(Charsets.UTF_8).use { reader -> reader.readText() }
                            collectFromFile(entry.name, text)
                        }
                    }
                }
            }

        services.forEach { (relPath, impls) ->
            val outFile = File(outRoot, relPath)
            outFile.parentFile.mkdirs()
            outFile.writeText(impls.joinToString("\n", postfix = "\n"), Charsets.UTF_8)
        }
    }
}

tasks.register<Jar>("fatJar") {
    archiveBaseName.set("legado-core-all")
    archiveVersion.set("")
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
    manifest {
        attributes["Multi-Release"] = "true"
    }
    dependsOn(mergeServices, configurations.runtimeClasspath)
    from(mergeServiceFilesDir)
    from(sourceSets.main.get().output) {
        exclude("META-INF/services/**")
    }
    from({
        configurations.runtimeClasspath.get()
            .filter { it.name.endsWith(".jar") }
            .map { zipTree(it) }
    }) {
        exclude(
            "META-INF/*.SF",
            "META-INF/*.DSA",
            "META-INF/*.RSA",
            "META-INF/MANIFEST.MF",
            "META-INF/services/**",
            "META-INF/versions/*/module-info.class",
            "module-info.class"
        )
    }
}
