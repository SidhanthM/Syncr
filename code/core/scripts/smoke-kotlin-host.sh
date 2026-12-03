#!/usr/bin/env bash
# Reuses an installed Gradle distribution's Kotlin compiler; downloads nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
java="${JAVA_HOME:+$JAVA_HOME/bin/}java"
# Versions follow the Android wrapper's Gradle distribution; none is spelled here.
if [[ -z "${KOTLIN_COMPILER_LIB:-}" ]]; then
  dist=$(sed -n 's|^distributionUrl=.*/\(.*\)\.zip$|\1|p' ../android/gradle/wrapper/gradle-wrapper.properties)
  [[ -n "$dist" ]] || { echo "BLOCKED: no distributionUrl in code/android/gradle/wrapper/gradle-wrapper.properties" >&2; exit 2; }
  compiler=$(find "${GRADLE_USER_HOME:-$HOME/.gradle}/wrapper/dists/$dist" -name 'kotlin-compiler-embeddable-*.jar' -print -quit 2>/dev/null || true)
  [[ -n "$compiler" ]] || { echo "BLOCKED: no Kotlin compiler under $dist; run code/android/gradlew --version, or set KOTLIN_COMPILER_LIB" >&2; exit 2; }
  KOTLIN_COMPILER_LIB="$(dirname "$compiler")"
fi
lib="$KOTLIN_COMPILER_LIB"
# The first <path>-<version>.jar.
jar() {
  local found=("$1"-[0-9]*.jar)
  [[ -f "${found[0]}" ]] || { echo "BLOCKED: missing local dependency $1-<version>.jar" >&2; exit 2; }
  printf '%s\n' "${found[0]}"
}
jar "$lib/kotlin-compiler-embeddable" >/dev/null
stdlib="$(jar "$lib/kotlin-stdlib")"
annotations="$(jar "$lib/annotations")"
jna="${JNA_JAR:-$(jar "$lib/plugins/jna")}"
[[ -f "$jna" ]] || { echo "BLOCKED: missing local dependency $jna" >&2; exit 2; }
mkdir -p examples/kotlin/build
"$java" -cp "$lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -jvm-target 17 -no-stdlib -no-reflect \
  -classpath "$stdlib:$jna:$annotations" \
  "${BINDINGS_DIR:-generated/kotlin}/dev/syncr/core/syncr_core.kt" examples/kotlin/Consumer.kt \
  -d examples/kotlin/build/consumer.jar
"$java" -Djna.library.path="${HOST_LIBRARY_DIR:-$PWD/generated/host}" \
  -cp "examples/kotlin/build/consumer.jar:$stdlib:$jna" dev.syncr.example.ConsumerKt
