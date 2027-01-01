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
subprojects {
    project.evaluationDependsOn(":app")
}

// The screenshot harness adds Flutter's integration_test plugin, which declares
// androidx.test with dynamic versions. Pin them so verification-metadata stays exact.
subprojects {
    configurations.configureEach {
        resolutionStrategy.eachDependency {
            when ("${requested.group}:${requested.name}") {
                "androidx.test:runner" -> useVersion("1.3.0")
                "androidx.test:rules" -> useVersion("1.2.0")
                "androidx.test.espresso:espresso-core" -> useVersion("3.3.0")
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
