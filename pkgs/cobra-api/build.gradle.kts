rootProject.layout.buildDirectory.set(file("../../build/cobra-api"))

subprojects {
    layout.buildDirectory.set(rootProject.layout.buildDirectory.dir(name))
}
