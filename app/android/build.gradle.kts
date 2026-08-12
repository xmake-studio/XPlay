allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// Raise compileSdk for plugin subprojects.
//
// Some plugins pin an older compileSdk than their own transitive dependencies
// demand — file_picker 10 compiles against 34 while
// flutter_plugin_android_lifecycle requires 36, which fails the AAR metadata
// check. compileSdk only decides which APIs are visible at compile time; it
// does not touch targetSdk or minSdk, so runtime behaviour and device support
// are unchanged.
//
// This has to be registered before the evaluationDependsOn block below, which
// forces evaluation and would make afterEvaluate too late to attach. :app is
// skipped because Flutter already configures it.
subprojects {
    if (project.name != "app") {
        afterEvaluate {
            extensions.findByName("android")?.let { extension ->
                if (extension is com.android.build.gradle.BaseExtension) {
                    extension.compileSdkVersion(36)
                }
            }
        }
    }
}

subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
