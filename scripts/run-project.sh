#!/usr/bin/env bash
# Run build-cache scenarios for one of the test projects.
#
# Usage:
#   run-project.sh [--cache=cold|warm] <project-dir-name> <version>
#   run-project.sh --vaadin-platform [--flow-version=<v>] [--cache=cold|warm] <project-dir-name> <version>
#
# The trailing <version> is interpreted per mode:
#   * Source mode (default): <version> is a Flow version. Builds the
#     project under <project-dir-name>/ against a locally-installed Flow,
#     applying the com.vaadin.flow plugin at that version.
#   * Published mode (--vaadin-platform): <version> is a Vaadin *platform*
#     version (25+). Builds the mirrored project under
#     platform/<project-dir-name>/ against published Vaadin artifacts,
#     applying the com.vaadin platform plugin at that version and
#     resolving com.vaadin:flow from Maven Central / the Vaadin
#     pre-releases repo. The Flow version is derived from the platform
#     version (scripts/resolve-flow-version.sh) unless --flow-version
#     overrides it.
#
# Options:
#   --vaadin-platform    Enable published mode: treat <version> as a Vaadin
#                        platform version (see above).
#   --flow-version=<v>   Published mode only: override the derived Flow
#                        version with <v>.
#   --cache-debug        Pass -Dorg.gradle.caching.debug=true to every Gradle
#                        invocation, so each cacheable task logs the
#                        individual inputs hashed into its build-cache key
#                        ("Appending ... to build cache key" lines) and the
#                        final key. Diffing those lines between two builds
#                        pinpoints which input changed — e.g. if scenario R
#                        ever regresses to a cache miss at a new path. Also
#                        enabled via CACHE_DEBUG=1.
#   --cc=off|on|both     Which configuration-cache passes cold mode runs over
#                        the scenario set. Default "both": the same scenarios
#                        run once with --no-configuration-cache and once with
#                        --configuration-cache, and each pass re-wipes the
#                        build cache so both start cold. The CC pass adds
#                        entry-fate assertions (stored / reused / no problems)
#                        and two CC-only scenarios, CC-FRESH and S. "off" is the
#                        historical behaviour; "on" is the quick way to
#                        iterate on a configuration-cache bug. In warm mode
#                        anything but "off" adds a single CC build.
#   --cache=cold         Wipe the local Gradle build cache
#                        ($GRADLE_USER_HOME/caches/build-cache-1 — defaults
#                        to ~/.gradle/caches/build-cache-1) before running,
#                        then run scenarios A–I plus R, per --cc pass. Use
#                        this to guarantee a cold start when validating
#                        cache-population behaviour.
#   --cache=warm         Default. Do NOT touch the local Gradle build cache.
#                        Run only the warm-cache assertion: clean build
#                        -> :vaadinBuildFrontend must come FROM-CACHE.
#                        Expects the cache to be already populated (e.g.
#                        from a prior cold run or a restored Actions cache).
#   --report=<path>      Where to write the run report (default
#                        <project-dir>/run-report.env). One KV file per
#                        invocation, written whether the run passes or
#                        fails, naming the scenario that failed and the
#                        assertion that failed it. scripts/report-summary.sh
#                        renders one or more of these; the CI workflows
#                        upload one per matrix entry so the run summary page
#                        can name the failed job and scenario.
#   --help, -h           Show this help and exit.
#
# Env:
#   GRADLE_BIN           Override the Gradle binary (default: ./gradlew in
#                        the project, else system 'gradle').
#   GRADLE_USER_HOME     Standard Gradle override. The wiped cache path
#                        is "${GRADLE_USER_HOME:-$HOME/.gradle}/caches/build-cache-1".
#   RUN_REPORT_FILE      Same as --report=<path>.
#   JOB_LABEL            Name recorded as the report's "job" field. Set by CI
#                        to the workflow job's own name (e.g.
#                        "cold / plain-jar / cc-on"); derived from the mode,
#                        project and configuration-cache pass when unset.
#
# All projects exercise the same scenarios in cold mode and the same
# single warm-cache assertion in warm mode. Each scenario also checks
# the produced bundle content (stats.json signature / staged marker),
# so a false cache hit serving a stale bundle is caught, not just a
# wrong task outcome.
#
# Cache-hit guards (bundle unchanged vs the scenario-A baseline):
#   A) Cold-cache restore:  build -> rm -rf build/ -> build   (FROM-CACHE)
#   I) Repeat build:        two identical builds in a row     (UP-TO-DATE
#                           on the 2nd)
#   B) Add test class:      non-input source added            (FROM-CACHE)
#   C) Edit resource:       messages.properties, not an input (FROM-CACHE)
#   E) Comment-only Java:   trailing comment, same bytecode   (FROM-CACHE)
#   R) Relocatability:      copy at a different absolute path (FROM-CACHE,
#                           then UP-TO-DATE on its repeat build)
# Cache-miss guards (NOT FROM-CACHE):
#   D) Modify @Route Java:  main-classpath bytecode changes (bundle same)
#   F) Add @JsModule:       project frontend module (bundle changes)
#   G) Edit index.html:     frontend template input (bundle changes)
#   H) Add-on dependency:   jar-carried frontend module (bundle changes)
#   M) contentSecurityPolicy build setting: each mode has its own cache entry,
#      and the archive's flow-build-info.json names the mode it was built for
#      (Flow versions with the setting only, vaadin/flow#28173)
#
# The configuration cache is a *mode*, not a separate feature: it changes WHEN
# a task's inputs are computed, and so what ends up in its build-cache key.
# vaadin/flow#25387 is precisely that — a build-cache key bug invisible with
# the configuration cache off. So the CC pass (--cc) re-runs the same scenarios
# with --configuration-cache and adds one assertion about the entry's fate:
#
#   A) STORED x2   `clean build ...` and `build ...` request different task
#                  sets, and the task set is part of an entry's identity
#   I) REUSED      the #25387 guard: nothing changed, so nothing may invalidate
#   B–G) REUSED    the uniform invariant — no ordinary source, resource or
#                  frontend edit may invalidate the entry (each of these also
#                  wipes build/ first, so this doubles as "deleting outputs
#                  must not invalidate it either")
#   R) STORED x2   the relocated copy excludes ./.gradle, so it has no entry
#   S) STORED      CC pass only: a file-based `files(...)` dependency (a
#                  contentless marker jar) must not make :vaadinBuildFrontend
#                  unserializable. The minimal reproducer of the
#                  classFinderClasspath defect — H trips the same one, but
#                  with a jar that also carries a frontend module, so a red H
#                  is ambiguous where a red S is not. First of the CC-only
#                  scenarios: one build, and the defect breaks the build.
#   CC-FRESH)      CC pass only: no src/main/frontend (as on a real checkout),
#                  store then reuse. Catches the plugin probing a directory
#                  that the build itself creates.
#   H) STORED      --init-script and a new -P property change the build logic,
#                  so a fresh entry is correct here. Runs LAST in the CC pass
#                  (in its normal place with CC off) because a plugin carrying
#                  the classFinderClasspath serialization defect fails the
#                  *build* here, which would otherwise abort the pass before R
#                  and CC-FRESH report. See run_scenario_h.
#
# A configuration-time input therefore reads as a red CC pass against a green
# CC-off pass, and Gradle names the offending path in the log.
#
# Every project's archive must contain META-INF/VAADIN/webapp/ after the
# build. A correctly behaving Flow Gradle plugin wires every Vaadin
# application archive task (jar, war, bootJar, shadowJar, custom Jar
# subclasses) to vaadinBuildFrontend; failures here surface plugin
# regressions that drop or narrow that wiring.
#
# Symmetric negative assertion: each project's sourcesJar and javadocJar
# must contain NO META-INF/VAADIN/* entries. A regression that
# over-eagerly wires bundle-staging into auxiliary Jar tasks (so the
# frontend bundle, flow-build-info.json, stats.json, etc. leak into
# sources/javadoc archives) surfaces here.

set -euo pipefail

# Colour output when stdout is a real terminal. NO_COLOR=1 disables;
# FORCE_COLOR=1 enables even when piped (e.g. `... | less -R` or in
# CI).
if [[ -n "${FORCE_COLOR:-}" ]] || { [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; }; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_DIM=''
  C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''
fi

section() {
  local rule="────────────────────────────────────────────────────────"
  # The label of the section in flight is what the run report calls the
  # failing scenario, so every scenario goes through here: A and R call
  # section() directly, the rest reach it via scenario_begin, and warm mode
  # has its own two. The project prefix is dropped — the report names the
  # project in its own field.
  CURRENT_SCENARIO=${1#"${project:-}: "}
  LAST_FAIL=""
  case "$CURRENT_SCENARIO" in
    Scenario*|warm-cache*) SCENARIO_COUNT=$((SCENARIO_COUNT + 1)) ;;
  esac
  printf '\n%s%s%s\n'   "${C_BOLD}${C_CYAN}" "$rule" "$C_RESET"
  printf '%s  %s%s\n'   "${C_BOLD}${C_CYAN}" "$1" "$C_RESET"
  printf '%s%s%s\n\n'   "${C_BOLD}${C_CYAN}" "$rule" "$C_RESET"
}

success_banner() {
  local rule="════════════════════════════════════════════════════════"
  printf '\n%s%s%s\n'   "${C_BOLD}${C_GREEN}" "$rule" "$C_RESET"
  printf '%s  %s%s\n'   "${C_BOLD}${C_GREEN}" "$1" "$C_RESET"
  printf '%s%s%s\n\n'   "${C_BOLD}${C_GREEN}" "$rule" "$C_RESET"
}

# Non-fatal note. Used where an assertion is deliberately downgraded
# because the cause is known and provably not the Flow plugin's.
warn() { printf '%sWARN%s %s\n' "$C_YELLOW$C_BOLD" "$C_RESET" "$1"; }

#---------------------------------------------------------------------
# Run report.
#
# One KV file per invocation, written by the EXIT trap whether the run
# passed or failed, so CI can answer "which job, which scenario, what
# assertion" from the run summary page without anyone opening a log.
# scripts/report-summary.sh renders one or more of these; the workflows
# upload one per matrix entry and aggregate them in a Summary job.
#
# Nothing new has to be measured for it: section() already names every
# scenario, every assertion already prints a one-line FAIL message, and
# `set -e` means the first failure is the last thing that happened.
#---------------------------------------------------------------------

# Resolved once the project dir is known, so a usage error — which exits
# before that — writes nothing.
REPORT_FILE=""
REPORT_OVERRIDE=${RUN_REPORT_FILE:-}

CURRENT_SCENARIO=""   # label of the section in flight, project prefix stripped
SCENARIO_COUNT=0      # scenarios entered so far (the PASS row's detail)
LAST_FAIL=""          # one-line message of the failing assertion
LAST_LOG=""           # log of the most recent Gradle invocation
LAST_ERR_LINE=""      # line and command captured by the ERR trap below
LAST_ERR_CMD=""

# Red FAIL line that also records itself for the report. The counterpart
# of warn() above, and of the fail() in assert-cc.sh /
# assert-task-outcome.sh — those run as separate processes, so their
# message is recovered by run_assert() instead.
fail_msg() {
  LAST_FAIL=$1
  printf '%sFAIL%s %s\n' "$C_RED$C_BOLD" "$C_RESET" "$1" >&2
}

# Strip ANSI colour and collapse to one line: report values are KV pairs,
# one per line, and the assert scripts colour their output.
report_scrub() {
  printf '%s' "$1" | sed -E $'s/\033\\[[0-9;]*m//g' | tr '\n' ' ' | cut -c1-300
}

# Run one of the standalone assert-*.sh scripts, echo its output, and on
# failure keep its FAIL line for the report. The output is captured rather
# than streamed (these are millisecond log greps), and `|| rc=$?` is
# load-bearing: a bare call would trip `set -e` before we could record.
run_assert() {
  local out rc=0 line=""
  out=$(bash "$@" 2>&1) || rc=$?
  if [[ -n "$out" ]]; then
    if [[ $rc -eq 0 ]]; then
      printf '%s\n' "$out"
    else
      printf '%s\n' "$out" >&2
    fi
  fi
  if [[ $rc -ne 0 ]]; then
    line=$(grep -m1 FAIL <<<"$out" || true)
    line=$(report_scrub "$line")
    LAST_FAIL=${line#FAIL }
    LAST_FAIL=${LAST_FAIL:-"$(basename "$1") exited ${rc}"}
  fi
  return "$rc"
}

# Write the report. Values are scrubbed to a single line each; the
# renderer, not the writer, escapes them for Markdown.
write_report() {
  local rc=$1
  [[ -n "$REPORT_FILE" ]] || return 0
  local status=PASS detail job log=$LAST_LOG
  log=${log#"${project_dir:-}/"}
  if [[ $rc -ne 0 ]]; then
    status=FAIL
    # Every assertion records a message; the fallback covers a bare
    # non-zero from something that is not an assertion at all.
    detail=${LAST_FAIL:-"exited ${rc} at line ${LAST_ERR_LINE:-?}: ${LAST_ERR_CMD:-unknown}"}
  else
    detail="${SCENARIO_COUNT} scenarios"
  fi
  job=${JOB_LABEL:-"${CACHE_MODE} / ${project:-?} / cc-${CC_PASS}"}
  {
    echo "job=$(report_scrub "$job")"
    echo "project=${project:-}"
    echo "mode=${CACHE_MODE}"
    echo "cc=${CC_PASS}"
    echo "status=${status}"
    echo "scenario=$(report_scrub "$CURRENT_SCENARIO")"
    echo "detail=$(report_scrub "$detail")"
    echo "log=$(report_scrub "$log")"
    echo "exit_code=${rc}"
    echo "err_line=${LAST_ERR_LINE}"
    echo "err_command=$(report_scrub "$LAST_ERR_CMD")"
    echo "scenarios=${SCENARIO_COUNT}"
    echo "duration=${SECONDS}"
  } > "$REPORT_FILE"
}

# Print the failing line and command before the shell exits via `set -e`.
# Makes silent exits (e.g. a substitution returning non-zero under
# pipefail) immediately diagnosable.
trap 'rc=$?; LAST_ERR_LINE=$LINENO; LAST_ERR_CMD=$BASH_COMMAND; printf "%srun-project: exit %s at line %s: %s%s\n" "$C_RED" "$rc" "$LINENO" "$BASH_COMMAND" "$C_RESET" >&2' ERR

# Stack of cleanup actions. Each scenario registers its undo (restore
# a backed-up file, delete a created file) BEFORE the destructive
# step, so an aborted run still leaves a clean working tree.
# Executed in LIFO order on script exit (success, failure, Ctrl-C).
pending_cleanups=()

register_cleanup() {
  pending_cleanups+=("$1")
}

flush_cleanups() {
  local i action
  for ((i=${#pending_cleanups[@]}-1; i>=0; i--)); do
    action="${pending_cleanups[$i]}"
    eval "$action" 2>/dev/null || true
  done
  pending_cleanups=()
}

# Every exit path — success, a failed assertion, Ctrl-C — reports first and
# undoes second: write_report reads the state the failure left behind, and
# flush_cleanups is what removes it.
on_exit() {
  local rc=$?
  write_report "$rc"
  flush_cleanups
}

trap on_exit EXIT

# Cold-mode scenarios are hermetic: scenario_begin records the current
# cleanup-stack depth (and wipes build/), scenario_end runs every cleanup
# registered since — in LIFO order — restoring the working tree
# immediately so one scenario's edit never leaks into the next. The EXIT
# trap still flushes anything left if a run aborts mid-scenario.
scenario_mark=0

scenario_begin() {
  section "$1"
  scenario_mark=${#pending_cleanups[@]}
  rm -rf "${BUILD_DIRS[@]}"
  # Remove Flow's packaged application bundle before every scenario.
  # Flow *reuses* an existing src/main/bundles/prod.bundle when it deems
  # the frontend compatible, so a bundle compiled by an earlier scenario
  # could be served unchanged even after a frontend edit — masking the
  # very change F/G/H assert. A fresh CI checkout never has this file, so
  # removing it makes local runs match CI: any build that actually
  # executes vaadinBuildFrontend compiles a bundle reflecting the current
  # sources. It is NOT a Gradle cache input, so FROM-CACHE scenarios are
  # unaffected (the task is restored from Gradle's cache, not recompiled).
  rm -rf "${MODULE_DIR}src/main/bundles" "${MODULE_DIR}src/main/dev-bundle"
}

scenario_end() {
  local i action
  for ((i=${#pending_cleanups[@]}-1; i>=scenario_mark; i--)); do
    action="${pending_cleanups[$i]}"
    eval "$action" 2>/dev/null || true
  done
  if [[ "$scenario_mark" -eq 0 ]]; then
    pending_cleanups=()
  else
    pending_cleanups=("${pending_cleanups[@]:0:scenario_mark}")
  fi
}

CACHE_MODE=warm
PLATFORM_MODE=0
FLOW_OVERRIDE=""
# When set, add -Dorg.gradle.caching.debug=true so Gradle logs every input
# hashed into each task's build-cache key. Enable with --cache-debug or
# CACHE_DEBUG=1.
CACHE_DEBUG=${CACHE_DEBUG:-0}

# Which configuration-cache passes cold mode runs over the scenario set:
# off (today's behaviour), on (every build under --configuration-cache), or
# both. See the pass loop at the bottom of this file.
CC_MODE=both

# The pass currently executing ("off" or "on"). Set by the pass loop and by
# warm mode; declared here so cc_on() is safe under `set -u` wherever it lands.
CC_PASS=off

# Validate and assign a --cache value (cold or warm).
set_cache_mode() {
  case "$1" in
    cold|warm)
      CACHE_MODE=$1
      ;;
    *)
      echo "run-project: --cache value must be 'cold' or 'warm' (got '$1')" >&2
      exit 2
      ;;
  esac
}

# Validate and assign a --cc value (off, on or both).
set_cc_mode() {
  case "$1" in
    off|on|both)
      CC_MODE=$1
      ;;
    *)
      echo "run-project: --cc value must be 'off', 'on' or 'both' (got '$1')" >&2
      exit 2
      ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cache=*)
      set_cache_mode "${1#--cache=}"
      shift
      ;;
    --cache)
      if [[ $# -lt 2 ]]; then
        echo "run-project: --cache requires a value (cold|warm)" >&2
        exit 2
      fi
      set_cache_mode "$2"
      shift 2
      ;;
    --cc=*)
      set_cc_mode "${1#--cc=}"
      shift
      ;;
    --cc)
      if [[ $# -lt 2 ]]; then
        echo "run-project: --cc requires a value (off|on|both)" >&2
        exit 2
      fi
      set_cc_mode "$2"
      shift 2
      ;;
    --vaadin-platform)
      PLATFORM_MODE=1
      shift
      ;;
    --cache-debug)
      CACHE_DEBUG=1
      shift
      ;;
    --report=*)
      REPORT_OVERRIDE="${1#--report=}"
      shift
      ;;
    --report)
      if [[ $# -lt 2 ]]; then
        echo "run-project: --report requires a value" >&2
        exit 2
      fi
      REPORT_OVERRIDE="$2"
      shift 2
      ;;
    --flow-version=*)
      FLOW_OVERRIDE="${1#--flow-version=}"
      shift
      ;;
    --flow-version)
      if [[ $# -lt 2 ]]; then
        echo "run-project: --flow-version requires a value" >&2
        exit 2
      fi
      FLOW_OVERRIDE="$2"
      shift 2
      ;;
    --help|-h)
      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "run-project: unknown option '$1'" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

repo_root=$(cd "$(dirname "$0")/.." && pwd)
script_dir="${repo_root}/scripts"

usage() {
  echo "usage: $0 [--cache=cold|warm] [--cache-debug] <project-dir-name> <version>" >&2
  echo "       $0 --vaadin-platform [--flow-version=<v>] [--cache=cold|warm] [--cache-debug] <project-dir-name> <version>" >&2
}

# Both modes take exactly <project> <version>; --vaadin-platform only
# changes how <version> is interpreted (Vaadin platform vs Flow).
if [[ $# -ne 2 ]]; then
  usage
  exit 2
fi
project=$1
version=$2

if [[ "$PLATFORM_MODE" -eq 1 ]]; then
  # <version> is a Vaadin platform version; the mirrored project lives
  # under platform/. Derive the Flow version unless --flow-version
  # overrides it.
  vaadin_version=$version
  if [[ -n "$FLOW_OVERRIDE" ]]; then
    flow_version=$FLOW_OVERRIDE
    echo "Vaadin ${vaadin_version} with Flow ${flow_version} (override)"
  else
    echo "Resolving Flow version for Vaadin ${vaadin_version}..."
    flow_version=$(bash "${script_dir}/resolve-flow-version.sh" "$vaadin_version")
    echo "Vaadin ${vaadin_version} -> Flow ${flow_version}"
  fi
  project_dir="${repo_root}/platform/${project}"
else
  if [[ -n "$FLOW_OVERRIDE" ]]; then
    echo "run-project: --flow-version is only valid with --vaadin-platform" >&2
    exit 2
  fi
  flow_version=$version
  project_dir="${repo_root}/${project}"
fi

if [[ ! -d "$project_dir" ]]; then
  echo "run-project: unknown project '${project}' (looked in ${project_dir})" >&2
  exit 2
fi

# The run report lands next to the scenario logs (both gitignored) unless
# --report / RUN_REPORT_FILE moves it. A relative override is resolved
# against the invocation directory, not the project dir we cd into below.
if [[ -n "$REPORT_OVERRIDE" ]]; then
  case "$REPORT_OVERRIDE" in
    /*) REPORT_FILE=$REPORT_OVERRIDE ;;
    *)  REPORT_FILE="$PWD/$REPORT_OVERRIDE" ;;
  esac
else
  REPORT_FILE="${project_dir}/run-report.env"
fi

# Wipe the shared local build cache. Cold mode calls this once per pass (see
# the pass loop at the bottom): scenario A asserts SUCCESS against a cold
# cache, so a second pass over the same scenarios has to start cold too.
wipe_build_cache() {
  local cache_dir="${GRADLE_USER_HOME:-$HOME/.gradle}/caches/build-cache-1"
  if [[ -d "$cache_dir" ]]; then
    echo "Clearing local Gradle build cache at ${cache_dir}"
    rm -rf "$cache_dir"
  else
    echo "Local Gradle build cache not present at ${cache_dir}; nothing to clear"
  fi
}

cd "$project_dir"

# Per-project parameters.
#
# The defaults describe a single-module project: sources at the project
# root, one build/ directory, the Vaadin task at the root of the build.
# multimodule-jar overrides all four — its Vaadin module is the :web
# subproject — which is why the scenarios below address source paths
# through $MODULE_DIR and the task through $VBF_TASK instead of
# hardcoding them.
MODULE_DIR=""                      # path prefix (trailing /) of the Vaadin module
VBF_TASK=":vaadinBuildFrontend"    # task path the scenarios assert on
BUILD_DIRS=(build)                 # build dirs wiped between scenarios
AUX_TASKS=(sourcesJar javadocJar)  # sources/javadoc tasks built alongside
ARCHIVE_TASK=":jar"                # path of the task that builds ARCHIVE_GLOB
# 1 when that archive task may rerun on a repeat build in the CC pass, which
# scenario I then reports as a warning. Only for shaded-jar; see its branch.
ARCHIVE_CC_RACE=0
# A plain-java sibling module whose jar lands on the Vaadin module's runtime
# classpath. Empty for single-module projects, which skips scenarios J and L.
LIB_PROJECT=""                     # its Gradle path (":lib")
LIB_DIR=""                         # its path prefix (trailing /)
LIB_JAR=""                         # the jar it builds
# Whether this project's plugin stack can build under Gradle's configuration
# cache at all. 0 skips the CC pass entirely: a CC-hostile plugin produces
# failures about *itself*, not about the Flow plugin, and Gradle 9 "gracefully
# degrades" (prints "Configuration cache disabled ..." and succeeds with no
# entry), which would leave every CC assertion measuring nothing. Probe before
# flipping it — see the recipe in README's "Configuration cache" section.
CC_COMPATIBLE=1                    # run the configuration-cache pass
# A configuration-cache invalidation reason that is *known* not to be the
# Flow plugin's doing, and must therefore not fail assert_cc_reused. Empty
# for every project but spring-boot-jar; see the comment on its case branch.
# It is a substring of Gradle's "Calculating task graph as configuration
# cache cannot be reused because ..." line, so it is narrow: any other
# invalidation — a moved cache key, a probed frontend dir, a sibling jar —
# still fails.
CC_REUSE_EXEMPT=""
case "$project" in
  plain-jar)
    BUILD_TASK="build"
    ARCHIVE_GLOB="build/libs/plain-jar.jar"
    BUNDLE_PREFIX=""
    SOURCES_JAR="build/libs/plain-jar-sources.jar"
    JAVADOC_JAR="build/libs/plain-jar-javadoc.jar"
    ;;
  war)
    BUILD_TASK="build"
    ARCHIVE_TASK=":war"
    ARCHIVE_GLOB="build/libs/war.war"
    BUNDLE_PREFIX="WEB-INF/classes/"
    SOURCES_JAR="build/libs/war-sources.jar"
    JAVADOC_JAR="build/libs/war-javadoc.jar"
    ;;
  spring-boot-jar)
    BUILD_TASK="bootJar"
    ARCHIVE_TASK=":bootJar"
    ARCHIVE_GLOB="build/libs/spring-boot-jar.jar"
    # Bundle prefix is "" (archive root), NOT "BOOT-INF/classes/". Since
    # Flow PR #25001 (25.3.0-alpha4) vaadinBuildFrontend writes to a
    # separate build/vaadin-build-frontend dir, and the bootJar packaging
    # stages that output at the archive root (META-INF/VAADIN/...) rather
    # than under BOOT-INF/classes/. See vaadin/flow#25021. Only empty
    # BOOT-INF/classes/META-INF/VAADIN/ dir placeholders remain there.
    BUNDLE_PREFIX=""
    SOURCES_JAR="build/libs/spring-boot-jar-sources.jar"
    JAVADOC_JAR="build/libs/spring-boot-jar-javadoc.jar"
    # The Spring Boot plugin probes build/classes/java/main while
    # *configuring* bootJar and records the probe as a configuration-cache
    # input, so the entry is invalidated by the build's own side effect:
    # "the file system entry 'build/classes/java/main' has been created"
    # on the build after a wiped build/, "... has been removed" on the
    # build after scenario_begin wipes it again. Since every cold-mode
    # scenario starts by wiping build/, the flip repeats for the whole CC
    # pass and no scenario would ever see a reused entry.
    #
    # Measured against Spring Boot 4.0.5 with the Vaadin plugin *removed*
    # (2026-08-29): plain java + org.springframework.boot reproduces it,
    # and only when bootJar is in the requested task set — `classes`,
    # `jar`, `sourcesJar javadocJar` all reuse the entry although
    # compileJava creates the same directory. So the directory being
    # created is not the trigger; configuring bootJar is. Not the Flow
    # plugin, and bounded upstream (a third identical build reuses).
    CC_REUSE_EXEMPT="build/classes/java/main"
    ;;
  shaded-jar)
    BUILD_TASK="shadowJar"
    ARCHIVE_TASK=":shadowJar"
    # A race in the Flow plugin (vaadin/flow#28182; set this back to 0 once it
    # is fixed), not in Shadow (without the Flow plugin the
    # repeat build is UP-TO-DATE). Every Jar task restores
    # flow-build-info.json in its doFirst. The configuration cache runs tasks
    # in parallel, so sourcesJar can restore it before Gradle fingerprints
    # shadowJar: the file is then an input in the first build and "has been
    # removed" in the next. Measured 2026-12-23: 6 of 7 repeat builds on Flow
    # main (0456fde4), 7 of 7 with vaadin/flow#28180 (d78e6898); plain-jar 0 of
    # 14. It costs a rerun, and it is timing, so a red scenario would be flaky.
    ARCHIVE_CC_RACE=1
    ARCHIVE_GLOB="build/libs/shaded-jar-all.jar"
    BUNDLE_PREFIX=""
    SOURCES_JAR="build/libs/shaded-jar-sources.jar"
    JAVADOC_JAR="build/libs/shaded-jar-javadoc.jar"
    ;;
  custom-jar-task)
    BUILD_TASK="customJar"
    ARCHIVE_TASK=":customJar"
    ARCHIVE_GLOB="build/libs/custom-jar.jar"
    BUNDLE_PREFIX=""
    SOURCES_JAR="build/libs/custom-jar-task-sources.jar"
    JAVADOC_JAR="build/libs/custom-jar-task-javadoc.jar"
    ;;
  custom-frontend-output)
    # Mirrors plain-jar; the project overrides
    # vaadin.frontendOutputDirectory in build.gradle. The plugin's
    # jar-packaging logic walks parentFile.parentFile from that path
    # to stage the bundle, so the in-archive layout still has
    # META-INF/VAADIN/webapp/ at the root — BUNDLE_PREFIX stays "".
    BUILD_TASK="build"
    ARCHIVE_GLOB="build/libs/custom-frontend-output.jar"
    BUNDLE_PREFIX=""
    SOURCES_JAR="build/libs/custom-frontend-output-sources.jar"
    JAVADOC_JAR="build/libs/custom-frontend-output-javadoc.jar"
    ;;
  multimodule-jar)
    # The only multi-module project: :lib (plain java) + :web (Vaadin,
    # depending on :lib). Everything the scenarios touch lives under web/,
    # and the task under test is :web:vaadinBuildFrontend. Both modules'
    # build dirs are wiped between scenarios so lib.jar is as absent at the
    # start of each scenario as it is in a fresh checkout — the state that
    # exposes vaadin/flow#25387 (see scenario I).
    MODULE_DIR="web/"
    VBF_TASK=":web:vaadinBuildFrontend"
    BUILD_DIRS=(build lib/build web/build)
    AUX_TASKS=(:web:sourcesJar :web:javadocJar)
    LIB_PROJECT=":lib"
    LIB_DIR="lib/"
    LIB_JAR="lib/build/libs/lib.jar"
    BUILD_TASK=":web:build"
    ARCHIVE_TASK=":web:jar"
    ARCHIVE_GLOB="web/build/libs/web.jar"
    BUNDLE_PREFIX=""
    SOURCES_JAR="web/build/libs/web-sources.jar"
    JAVADOC_JAR="web/build/libs/web-javadoc.jar"
    # vaadin/flow#25387 only manifests under Gradle's configuration cache
    # (verified against Vaadin 25.2.6: without it the repeat build is
    # UP-TO-DATE even on the broken plugin). That is the CC pass's job now —
    # every project runs it, so this branch needs no special casing. See
    # scenario I, where the invalidating file is the sibling module's jar.
    ;;
  *)
    echo "run-project: unknown project '${project}'" >&2
    exit 2
    ;;
esac

# --stacktrace: a failure that Gradle sums up in one line (e.g. "Plugin ...
# was not found", which hides the dependency download that actually failed)
# would otherwise leave nothing to go on in a CI log. It prints only on
# failure, so passing builds and the log parsers are unaffected.
GRADLE_ARGS=(
  "--build-cache"
  "--console=plain"
  "--stacktrace"
  "--no-daemon"
  "-Pvaadin.productionMode"
  "-PflowVersion=${flow_version}"
)
# Published mode also drives the com.vaadin platform plugin version.
if [[ "$PLATFORM_MODE" -eq 1 ]]; then
  GRADLE_ARGS+=("-PvaadinVersion=${vaadin_version}")
fi
# Log the individual inputs hashed into each task's build-cache key.
if [[ "$CACHE_DEBUG" -eq 1 ]]; then
  GRADLE_ARGS+=("-Dorg.gradle.caching.debug=true")
fi

# Prefer the project's Gradle wrapper if present so the suite works
# without a system Gradle install. Fall back to system `gradle`.
# Callers can force a specific binary by exporting GRADLE_BIN.
if [[ -z "${GRADLE_BIN:-}" ]]; then
  if [[ -x ./gradlew ]]; then
    GRADLE_BIN=./gradlew
  else
    GRADLE_BIN=gradle
  fi
fi
echo "Using gradle binary: ${GRADLE_BIN}"

# Configuration-cache flags, spliced AFTER GRADLE_ARGS so they always win.
#
# Default OFF and *explicitly* so: the CC-off pass is only meaningful with the
# configuration cache actually off, and it must stay immune to an ambient
# org.gradle.configuration-cache=true in the user's ~/.gradle/gradle.properties
# (the repo's gradle.properties only sets versions, so it does not shadow
# one). Gradle 9.3 still defaults to off, but the suite must not depend on that.
CC_FLAG=(--no-configuration-cache)

# Flags for the CC pass. --configuration-cache-problems=fail is already Gradle
# 9.3's default; stated explicitly because org.gradle.configuration-cache.
# problems=warn in a user's gradle.properties would let a problem-ridden entry
# be stored and quietly weaken every CC assertion.
CC_FLAG_ON=(--configuration-cache --configuration-cache-problems=fail)

run_gradle() {
  local log=$1; shift
  # The report names the log of the last build, which is the one a failing
  # assertion is about.
  LAST_LOG=$log
  # Disable set -e around the pipeline so we can return gradle's exit
  # code (PIPESTATUS[0]) rather than having the pipe trigger an exit
  # before `return` runs. The caller's set -e still applies.
  set +e
  "$GRADLE_BIN" "$@" "${GRADLE_ARGS[@]}" "${CC_FLAG[@]}" 2>&1 | tee "$log"
  local rc=${PIPESTATUS[0]}
  set -e
  if [[ $rc -ne 0 ]]; then
    LAST_FAIL="gradle exited ${rc} (see ${log})"
    echo "run-project: gradle exited ${rc} (see $(pwd)/${log})" >&2
  fi
  return "$rc"
}

assert_archive_has_bundle() {
  local archive=$1
  local prefix=$2
  local marker="${prefix}META-INF/VAADIN/webapp/"
  if [[ ! -f "$archive" ]]; then
    fail_msg "archive not found: ${archive}"
    return 1
  fi
  # `|| true` so that a no-match grep (exit 1) under pipefail does not
  # propagate non-zero out of the substitution and silently terminate
  # the script via set -e.
  local hits
  hits=$(unzip -l "$archive" | grep -cF "${marker}" || true)
  if [[ "${hits:-0}" -eq 0 ]]; then
    fail_msg "archive ${archive} missing ${marker}"
    unzip -l "$archive" | grep -F "META-INF/VAADIN" >&2 || true
    return 1
  fi
  printf '%sOK  %s archive %s contains %s (%s entries)\n' "$C_GREEN$C_BOLD" "$C_RESET" "$archive" "$marker" "$hits"
  assert_single_chunk_set "$archive" "${prefix}META-INF/VAADIN/webapp/VAADIN/build/" "archive ${archive}"
}

# Assert that a bundle holds the chunks of exactly one build: one
# indexhtml-<hash>.js entry under <dir> in the zip <archive> (an application
# archive, or src/main/bundles/prod.bundle).
#
# Vite does not empty its output folder in a production build, and every chunk
# name carries a content hash, so a rebuild without a clean used to leave the
# chunks of each earlier build next to the new ones: in the output folder, the
# archive and prod.bundle (vaadin/flow#26863, fixed by vaadin/flow#26864). The
# entry point is the one chunk every build has exactly once, so counting it
# counts builds. The .br/.gz copies do not end in .js and are not counted.
#
# Holds on every Flow version for the scenarios that start from a wiped build
# dir. Scenario K rebuilds over an earlier build, and so do J-3 and L-3; J
# and L run after K, which fails first on a Flow without the fix.
assert_single_chunk_set() {
  local archive=$1 dir=$2 what=$3 entries count
  entries=$(unzip -Z1 "$archive" 2>/dev/null \
    | grep -E "^${dir}indexhtml-[^/]*\.js$" || true)
  count=$(printf '%s' "$entries" | grep -c . || true)
  if [[ "${count:-0}" -ne 1 ]]; then
    fail_msg "${what} holds ${count} sets of chunks (expected 1): ${entries//$'\n'/ }"
    return 1
  fi
  printf '%sOK  %s %s holds one set of chunks (%s)\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "$what" "${entries##*/}"
}

# Negative counterpart of assert_archive_has_bundle: sources and javadoc
# jars must be clean of every META-INF/VAADIN/* entry the Flow plugin
# stages (frontend bundle, flow-build-info.json, stats.json, etc.). A
# regression that wires bundle-staging into auxiliary Jar tasks surfaces
# here.
assert_archive_lacks_vaadin_staging() {
  local archive=$1
  local marker="META-INF/VAADIN/"
  if [[ ! -f "$archive" ]]; then
    fail_msg "archive not found: ${archive}"
    return 1
  fi
  local hits
  hits=$(unzip -l "$archive" | grep -cF "$marker" || true)
  if [[ "${hits:-0}" -gt 0 ]]; then
    fail_msg "archive ${archive} must not contain ${marker} (${hits} entries)"
    unzip -l "$archive" | grep -F "$marker" >&2 || true
    return 1
  fi
  printf '%sOK  %s archive %s clean of %s\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "$archive" "$marker"
}

assert_outcome() {
  run_assert "${script_dir}/assert-task-outcome.sh" "$@"
}

# Assert that the archive task was UP-TO-DATE in a repeat build. A warning
# instead for a project with ARCHIVE_CC_RACE, in the CC pass only.
assert_archive_up_to_date() {
  local log=$1
  if cc_on && [[ "$ARCHIVE_CC_RACE" -eq 1 ]] &&
     ! bash "${script_dir}/assert-task-outcome.sh" "$log" "$ARCHIVE_TASK" UP-TO-DATE \
       >/dev/null 2>&1; then
    # Still fails when the task is missing from the log.
    grep -qE "^> Task ${ARCHIVE_TASK}( |$)" "$log" || {
      fail_msg "task ${ARCHIVE_TASK} did not appear in ${log}"
      return 1
    }
    warn "${ARCHIVE_TASK} not UP-TO-DATE in a repeat build, exempt: race on flow-build-info.json in the Flow plugin"
    return 0
  fi
  assert_outcome "$log" "$ARCHIVE_TASK" UP-TO-DATE
}

# Configuration-cache assertions. scripts/assert-cc.sh carries the Gradle 9.3
# message reference these parse, plus the three traps that make a naive grep
# useless: "Reusing configuration cache." is printed optimistically *before*
# execution, "entry updated for ..." is a third state, and a gracefully
# degraded build succeeds with no entry at all.
#
# The entry's fate is a sharper diagnostic than the task outcome alone, because
# Gradle names the input that invalidated it — "... cannot be reused because
# file 'lib/build/libs/lib.jar' has changed" points straight at
# vaadin/flow#25387.
#
# They are deliberately no-ops outside the CC pass. That is what lets the
# scenario set stay single-sourced: each scenario states its configuration-cache
# expectation once, inline and unconditionally, and the CC-off pass simply skips
# it instead of the file carrying two copies of every scenario body.
cc_on() { [[ "$CC_PASS" == "on" ]]; }

assert_cc_stored()      { cc_on || return 0; run_assert "${script_dir}/assert-cc.sh" "$1" STORED; }
# REUSED, unless the entry was invalidated for this project's exempt reason
# (CC_REUSE_EXEMPT). The exemption is checked first and quietly: assert-cc.sh
# NOT_REUSED with a reason substring succeeds only when the entry really was
# not reused *and* Gradle's stated reason matches, so an entry that was reused
# falls through to the REUSED assertion below and still passes. Anything
# invalidated for any other reason fails as before.
assert_cc_reused() {
  local log=$1
  cc_on || return 0
  if [[ -n "$CC_REUSE_EXEMPT" ]] &&
     bash "${script_dir}/assert-cc.sh" "$log" NOT_REUSED "$CC_REUSE_EXEMPT" \
       >/dev/null 2>&1; then
    warn "configuration cache entry not reused, exempt: ${CC_REUSE_EXEMPT} (not the Flow plugin)"
    return 0
  fi
  run_assert "${script_dir}/assert-cc.sh" "$log" REUSED
}
assert_cc_no_problems() { cc_on || return 0; run_assert "${script_dir}/assert-cc.sh" "$1" NO_PROBLEMS; }

# Unused by the scenarios below: it exists for the inverse investigation —
# pinning a *known* invalidation while an upstream fix is pending, so that a
# red scenario becomes a machine-checked bug report instead of a note in a log.
assert_cc_not_reused() {
  local log=$1 reason=${2:-}
  cc_on || return 0
  if [[ -n "$reason" ]]; then
    run_assert "${script_dir}/assert-cc.sh" "$log" NOT_REUSED "$reason"
  else
    run_assert "${script_dir}/assert-cc.sh" "$log" NOT_REUSED
  fi
}

# Delete every stored configuration-cache entry for this build.
#
# Gradle keeps them in the *build root's* .gradle/configuration-cache — for
# multimodule-jar that is multimodule-jar/.gradle/configuration-cache, not
# web/.gradle. Entries for different requested task sets coexist there, so "the
# previous build stored one" is not a reset; removing the directory is.
#
# Called only where a scenario's premise is a freshly stored entry (A, I and
# CC-FRESH). Everything else deliberately inherits the previous scenario's
# entry, because inheriting is what makes "an ordinary edit must not invalidate
# it" testable at all. Before this existed, scenario I's *first* build reused
# whatever scenario A had left behind, which made its "two identical builds"
# really the run's third and fourth.
cc_reset() {
  rm -rf .gradle/configuration-cache
}

#---------------------------------------------------------------------
# Bundle-content assertions (#2). Outcome checks alone cannot tell a
# correct cache hit from a false hit that served a *stale* bundle, so we
# also fingerprint the produced bundle. We use it two ways:
#   * a signature proves a FROM-CACHE restore served the *same* bundle,
#     or that a real frontend change produced a *different* one;
#   * targeted greps confirm a specific module/marker is present.
#
# The signature is a normalized hash of META-INF/VAADIN/config/stats.json,
# which records the bundle's frontendHashes + packageJsonHash +
# bundleImports + npmModules — the true digest of frontend state. We hash
# stats.json rather than the produced .js chunks because the bundler
# tree-shakes an unused module out of the compiled output (so an added
# @JsModule can leave the chunks byte-identical) while stats.json still
# records the new import. Normalization strips all whitespace and drops
# the "pre-compiled" flag, because Flow writes stats.json pretty-printed
# when it *compiles* the bundle but compact (and flagged pre-compiled)
# when it *reuses* the packaged bundle — formatting that must not by
# itself read as a bundle change. (scenario_begin removes the packaged
# bundle so any build that executes vaadinBuildFrontend compiles fresh
# and stats.json reflects the current sources.)
#---------------------------------------------------------------------
BASELINE_SIG=""

bundle_signature() {
  local archive=$1 prefix=$2 raw
  # Guard unzip: it exits 11 ("no matching files") when stats.json is
  # absent. Under `set -euo pipefail` an unguarded unzip in this
  # command substitution propagates that 11 straight through the
  # caller's `X=$(bundle_signature ...)` assignment — killing the script
  # with a bare exit code, past both the ERR trap and any FAIL branch.
  # `|| raw=""` turns "absent" into an empty signature so callers detect
  # it explicitly (see capture_baseline_signature / assert_signature_*).
  raw=$(unzip -p "$archive" "${prefix}META-INF/VAADIN/config/stats.json" 2>/dev/null) || raw=""
  [[ -z "$raw" ]] && return 0
  printf '%s' "$raw" \
    | tr -d ' \t\n\r' \
    | sed -E 's/,?"pre-compiled":(true|false)//g; s/,\}/}/g' \
    | sha256sum | cut -d' ' -f1
}

capture_baseline_signature() {
  BASELINE_SIG=$(bundle_signature "$1" "$2")
  if [[ -z "$BASELINE_SIG" ]]; then
    fail_msg "could not read ${2}META-INF/VAADIN/config/stats.json from ${1} to capture baseline signature"
    printf '       archive VAADIN staging actually present:\n' >&2
    unzip -l "$1" | grep -F "META-INF/VAADIN" >&2 || printf '       (none)\n' >&2
    return 1
  fi
  printf '%sOK  %s baseline bundle signature %s captured\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "${BASELINE_SIG:0:12}"
}

assert_signature_same() {
  local archive=$1 prefix=$2 sig
  sig=$(bundle_signature "$archive" "$prefix")
  if [[ "$sig" != "$BASELINE_SIG" ]]; then
    fail_msg "bundle signature changed (${sig:0:12} != baseline ${BASELINE_SIG:0:12}): a cache hit served a different bundle"
    return 1
  fi
  printf '%sOK  %s bundle signature matches baseline (%s)\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "${sig:0:12}"
}

assert_signature_differs() {
  local archive=$1 prefix=$2 sig
  sig=$(bundle_signature "$archive" "$prefix")
  if [[ -z "$sig" ]]; then
    fail_msg "could not read stats.json from ${archive}"
    return 1
  fi
  if [[ "$sig" == "$BASELINE_SIG" ]]; then
    fail_msg "bundle signature unchanged (${sig:0:12}): the frontend change never reached the bundle"
    return 1
  fi
  printf '%sOK  %s bundle signature differs from baseline (%s vs %s)\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "${sig:0:12}" "${BASELINE_SIG:0:12}"
}

# Assert a named file inside the archive contains a marker string.
assert_bundle_file_contains() {
  local archive=$1 inner=$2 marker=$3 hits
  hits=$(unzip -p "$archive" "$inner" 2>/dev/null | grep -cF "$marker" || true)
  if [[ "${hits:-0}" -eq 0 ]]; then
    fail_msg "${inner} in ${archive} missing expected marker ${marker}"
    return 1
  fi
  printf '%sOK  %s %s contains %s (%s)\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "$inner" "$marker" "$hits"
}

# Count the built JavaScript chunks in the archive that contain <marker>. The
# chunk names carry a content hash, so they are matched by glob.
bundle_chunks_with() {
  unzip -p "$ARCHIVE_GLOB" "${BUNDLE_PREFIX}META-INF/VAADIN/webapp/VAADIN/build/*.js" \
    2>/dev/null | grep -acF "$1" || true
}

assert_bundle_chunks_contain() {
  local hits
  hits=$(bundle_chunks_with "$1")
  if [[ "${hits:-0}" -eq 0 ]]; then
    fail_msg "no built chunk in ${ARCHIVE_GLOB} contains ${1}"
    return 1
  fi
  printf '%sOK  %s built chunks contain %s\n' "$C_GREEN$C_BOLD" "$C_RESET" "$1"
}

assert_bundle_chunks_lack() {
  local hits
  hits=$(bundle_chunks_with "$1")
  if [[ "${hits:-0}" -ne 0 ]]; then
    fail_msg "a built chunk in ${ARCHIVE_GLOB} still contains ${1}, from an earlier build"
    return 1
  fi
  printf '%sOK  %s no built chunk contains %s\n' "$C_GREEN$C_BOLD" "$C_RESET" "$1"
}

# Assert the Content Security Policy mode recorded in the archive's
# flow-build-info.json, which is what the application runs with in production.
# stats.json does not record it, so the bundle signature cannot see it.
assert_build_info_mode() {
  local expected=$1 actual
  actual=$(unzip -p "$ARCHIVE_GLOB" "${BUNDLE_PREFIX}META-INF/VAADIN/config/flow-build-info.json" \
    2>/dev/null | tr -d ' \t\n\r' \
    | sed -nE 's/.*"contentSecurityPolicy":"([^"]*)".*/\1/p' || true)
  if [[ "$actual" != "$expected" ]]; then
    fail_msg "flow-build-info.json in ${ARCHIVE_GLOB} has contentSecurityPolicy '${actual:-<absent>}', expected '${expected}'"
    return 1
  fi
  printf '%sOK  %s flow-build-info.json has contentSecurityPolicy %s\n' \
    "$C_GREEN$C_BOLD" "$C_RESET" "$actual"
}

# Build the demo-addon fixture jar used by scenario H. Idempotent and
# incremental, so re-running per project is cheap. Uses the same Flow
# version as the project under test so it resolves in both modes.
build_addon_jar() {
  local addon_dir="${repo_root}/fixtures/demo-addon"
  echo "Building add-on fixture jar (${addon_dir})"
  "$GRADLE_BIN" -p "$addon_dir" jar \
    --console=plain --stacktrace --no-daemon "-PflowVersion=${flow_version}" \
    > "${project_dir}/scenario-h-addon.log" 2>&1 || {
      echo "run-project: failed to build add-on fixture (see ${project_dir}/scenario-h-addon.log)" >&2
      return 1
    }
}

# Build the contentless marker jar used by scenario S, and set $MARKER_JAR.
#
# Unlike the demo-addon fixture this jar carries no classes and no frontend
# resources at all — one text file — because scenario S tests the *shape* of a
# dependency (`files(...)`), not anything the jar contains. Built with the
# JDK's `jar` rather than as a Gradle fixture project: there is nothing to
# compile, and a whole Gradle build per project would cost more than the
# scenario it feeds. Idempotent, and trivially so: the contents never change,
# so an existing jar is always current.
MARKER_JAR=""   # set by build_marker_jar; read by scenario S

build_marker_jar() {
  MARKER_JAR="${repo_root}/fixtures/build/marker-lib.jar"
  if [[ -f "$MARKER_JAR" ]]; then
    return 0
  fi
  local jar_bin=jar
  if ! command -v jar >/dev/null 2>&1; then
    if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/jar" ]]; then
      jar_bin="${JAVA_HOME}/bin/jar"
    else
      echo "run-project: scenario S needs the JDK's 'jar' tool (not on PATH, and \$JAVA_HOME/bin/jar is missing)" >&2
      return 1
    fi
  fi
  local stage="${repo_root}/fixtures/build/marker-lib"
  rm -rf "$stage"
  mkdir -p "$stage" "$(dirname "$MARKER_JAR")"
  printf 'Scenario S file-dependency marker. Contents deliberately irrelevant.\n' \
    > "${stage}/marker.txt"
  "$jar_bin" cf "$MARKER_JAR" -C "$stage" .
  rm -rf "$stage"
  echo "Built scenario-S marker jar: ${MARKER_JAR}"
}

#---------------------------------------------------------------------
# Warm-cache mode: skip the cold scenarios, run only the FROM-CACHE assertion.
# Mirrors what happens when a fresh CI runner restores a build-cache
# from Actions cache storage and is then asked to build.
#---------------------------------------------------------------------
if [[ "$CACHE_MODE" == "warm" ]]; then
  CC_PASS=off
  section "${project}: warm-cache assertion"
  run_gradle warm.log clean "$BUILD_TASK" "${AUX_TASKS[@]}"
  assert_outcome warm.log "$VBF_TASK" FROM-CACHE
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
  assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"

  # Same restored build cache, now with the configuration cache on. This is the
  # one combination cold mode cannot reproduce: a *fresh runner* that has a
  # populated build cache but no configuration-cache entry (entries live in the
  # project's .gradle/ and are never persisted across CI jobs), so it must store
  # a clean entry and still restore the task from the build cache.
  #
  # Asserts STORED, never REUSED: the requested task set is part of an entry's
  # identity, and this invocation's `clean` makes it a set no other scenario
  # uses, so it legitimately gets an entry of its own.
  if [[ "$CC_MODE" != "off" && "$CC_COMPATIBLE" -eq 1 ]]; then
    CC_PASS=on
    section "${project}: warm-cache assertion (configuration cache)"
    cc_reset
    CC_FLAG=("${CC_FLAG_ON[@]}")
    run_gradle warm-cc.log clean "$BUILD_TASK" "${AUX_TASKS[@]}"
    CC_FLAG=(--no-configuration-cache)
    assert_cc_stored warm-cc.log
    assert_cc_no_problems warm-cc.log
    assert_outcome warm-cc.log "$VBF_TASK" FROM-CACHE
    assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  fi

  success_banner "${project}: warm-cache assertion passed"
  exit 0
fi

#---------------------------------------------------------------------
# Cold-cache mode: scenarios A–I plus R — uniform across all projects.
#
# Cache-hit guards (bundle unchanged):
#   A  cold restore         build → rm build/ → build          FROM-CACHE
#   I  repeat build         two identical builds in a row       UP-TO-DATE
#   B  add test class       non-input source added             FROM-CACHE
#   C  edit resource        messages.properties (not an input) FROM-CACHE
#   E  comment-only Java    byte-identical bytecode            FROM-CACHE
#   R  relocatability       copy at a different absolute path  FROM-CACHE,
#                           then UP-TO-DATE on its repeat build
# Cache-miss guards (must NOT come FROM-CACHE):
#   D  edit @Route Java     main-classpath bytecode changes (bundle same)
#   F  add @JsModule         project frontend module (bundle changes)
#   G  edit index.html       frontend template input (bundle changes)
#   H  add-on dependency     jar-carried frontend module (bundle changes)
#   J  JS in a sibling jar   same-length @JsExpression edit in :lib, so
#                            lib.jar keeps its size (bundle changes);
#                            multi-module projects on Flow 25.4+ only;
#                            runs after K. Where Flow has the
#                            contentSecurityPolicy setting, also: a bundle
#                            that `off` kept must not reach a `strict` build
#   K  rebuild, no clean     frontend change over an earlier build: one set
#                            of chunks in the archive and prod.bundle, then
#                            FROM-CACHE after a wipe; runs just before J
#                            (red on Flow without vaadin/flow#26864)
#   L  frontend file in a    same-length edit of a META-INF/frontend file
#      sibling jar           in :lib, so lib.jar keeps its size (bundle
#                            changes); multi-module projects only; runs
#                            after J
#   M  build setting         contentSecurityPolicy: a changed mode misses, a
#                            repeated one hits, and the archive's build info
#                            names it; Flow with vaadin/flow#28173 only;
#                            runs last, after L
#
# Every scenario also asserts the produced bundle content: hits keep the
# baseline stats.json signature; frontend-changing misses (F/G/H) change
# it (and stage the expected marker), catching a stale-restore false hit.
# J and L check for their markers in the built chunks instead (see the
# scenarios).
# Every archive check also asserts one set of chunks (one indexhtml-*.js).
#---------------------------------------------------------------------

STATS_INNER="${BUNDLE_PREFIX}META-INF/VAADIN/config/stats.json"
INDEX_INNER="${BUNDLE_PREFIX}META-INF/VAADIN/webapp/index.html"
view="${MODULE_DIR}src/main/java/com/example/HelloView.java"

# Whether the Flow version under test has declared JavaScript
# (`@JsDefinition` / `@JsExpression`, generated into the bundle), which
# scenario J needs. Added in Flow 25.4; compares major.minor only, so
# 25.4-SNAPSHOT and 25.4.0-alpha5 both qualify.
flow_has_js_definitions() {
  local major minor
  [[ "$flow_version" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  (( major > 25 || (major == 25 && minor >= 4) ))
}

# Whether the flow-server jar under test contains <class> (a jar entry path,
# e.g. com/vaadin/flow/js/JsStringFallback.class). For an API a version number
# cannot pin down: it can land in a SNAPSHOT before any release has it, or
# reach a maintenance branch as a cherry-pick. Call it after a build has
# resolved the dependencies (scenario A), so the jar is on disk.
#
# Looks where Gradle took the jar from: mavenLocal in source mode (the Flow the
# workflow installed), else Gradle's own module cache (published mode, and a
# source-mode run against a published flow_version). Returns 2, with a failure
# message, when there is no jar: a silent "no" would make the gated check
# vanish.
flow_has_class() {
  local class=$1
  find_flow_server_jar || return 2
  # unzip with a member name exits 0 when it is there and 11 when it is not.
  # Not `unzip -Z1 | grep -q`: grep -q exits on the first match, unzip then
  # dies of SIGPIPE, and under pipefail a present class reads as absent.
  unzip -l "$FLOW_SERVER_JAR" "$class" >/dev/null 2>&1
}

# Whether the Flow under test has the contentSecurityPolicy build setting
# (vaadin/flow#28173), which scenario M and steps J-4/J-5 need. Probes a method
# that change added, not the produced archive: a plugin that stopped writing
# the mode must fail those checks, not skip them. Returns 2 like flow_has_class.
flow_has_csp_build_setting() {
  local hits
  find_flow_server_jar || return 2
  hits=$(unzip -p "$FLOW_SERVER_JAR" com/vaadin/flow/server/BuildTimeProperties.class \
    2>/dev/null | grep -acF getContentSecurityPolicyMode || true)
  [[ "${hits:-0}" -gt 0 ]]
}

# Set $FLOW_SERVER_JAR for the two probes above; 2 when there is no jar.
FLOW_SERVER_JAR=""
find_flow_server_jar() {
  local jar="" candidates=()
  local m2="${HOME}/.m2/repository/com/vaadin/flow-server/${flow_version}/flow-server-${flow_version}.jar"
  local g_cache="${GRADLE_USER_HOME:-$HOME/.gradle}/caches/modules-2/files-2.1/com.vaadin/flow-server/${flow_version}"
  if [[ "$PLATFORM_MODE" -eq 0 && -f "$m2" ]]; then
    jar=$m2
  elif [[ -d "$g_cache" ]]; then
    # A SNAPSHOT can sit there in several timestamped copies; take the newest.
    mapfile -t candidates < <(find "$g_cache" -name 'flow-server-*.jar' \
      ! -name '*-sources.jar' ! -name '*-javadoc.jar' -printf '%T@ %p\n' \
      | sort -rn | cut -d' ' -f2-)
    jar=${candidates[0]:-}
  fi
  if [[ -z "$jar" ]]; then
    fail_msg "could not find the flow-server ${flow_version} jar (looked in ${m2} and ${g_cache})"
    return 2
  fi
  FLOW_SERVER_JAR=$jar
}

# Size of a file in bytes, portable across GNU and BSD.
file_size() { wc -c < "$1" | tr -d ' '; }

# The precondition of every same-size step in J and L: $LIB_JAR changed
# content but kept its size, so a name+size fingerprint cannot tell the two
# builds apart. Without it a green step would prove nothing.
assert_lib_jar_size_kept() {
  local step=$1 before=$2 after
  after=$(file_size "$LIB_JAR")
  if [[ "$after" != "$before" ]]; then
    fail_msg "precondition: ${LIB_JAR} changed size (${before} -> ${after}), so ${step} does not test a same-size jar"
    return 1
  fi
}

# Scenario J: declared JavaScript in a sibling module's jar.
#
# Since Flow 25.4, the JavaScript of a `@JsDefinition` interface lives in the
# class's bytecode, and vaadinBuildFrontend generates it into the bundle for
# every such class on the classpath that the app can reach — including
# classes in dependency jars. So a change in a dependency jar's bytecode alone
# can now change the bundle, the way only a jar's frontend resources could
# before (scenario H).
#
# "Can reach": since vaadin/flow#27077 (25.4.0-beta2) an optimized production
# build bundles only the definitions reachable from a route, so HelloView
# calls the fixture. Only when the jar has JsInvokers: that is the type the
# call goes through, and the pre-releases without it (25.4.0-alpha5) bundle
# every definition anyway. The call is added once, in J-1, so in J-2 and J-3
# only :lib changes.
#
# The guarded defect: the plugin folds the dependency jars into a
# `dependencyJarFingerprint` @Input built from each jar's *name and size*,
# not its content. A same-length edit of the JavaScript in :lib rebuilds
# lib.jar with the same size, so the task's key does not move:
#   * with a shared cache, a fresh checkout restores the old bundle
#     (FROM-CACHE) — step J-2;
#   * locally, the task stays UP-TO-DATE on the old bundle — step J-3.
# Either way the app ships the old JavaScript. Reproduced end to end on
# Flow 25.4.0-alpha5 (2026-11-05); fixed by vaadin/flow#27449 (main, and 25.4
# through #27466), which tracks sibling jars by content. Scenario D does not catch it: there the
# bytecode is in the project's own classes, which are content-hashed, and
# the bundle does not change.
#
# Each step uses a marker never built before in this pass, so a cache hit
# can only be the wrong one. The markers have equal length; the init script
# stores lib.jar's entries uncompressed, so equal-length constants give an
# equal-size jar, and each step checks that precondition before trusting
# the outcome — without it a green step would prove nothing.
#
# When the Flow under test has @JsStringFallback, the interface carries it
# too, and every step checks that the archive's
# META-INF/VAADIN/config/js-string-fallbacks.json names it. The build writes
# that file next to stats.json, not into it, so the signature cannot see it.
# Probed in the flow-server jar (flow_has_class), not keyed on a version: it
# reached 25.4 as a cherry-pick (vaadin/flow#27365).
run_scenario_j() {
if [[ -z "$LIB_PROJECT" ]]; then
  return 0
fi
if ! flow_has_js_definitions; then
  section "${project}: Scenario J skipped (Flow ${flow_version} has no @JsDefinition; needs 25.4+)"
  return 0
fi
j_fallback=0
j_probe=0
flow_has_class com/vaadin/flow/js/JsStringFallback.class || j_probe=$?
case $j_probe in
  0) j_fallback=1 ;;
  2) return 1 ;;
esac
j_csp=0
j_probe=0
flow_has_csp_build_setting || j_probe=$?
case $j_probe in
  0) j_csp=1 ;;
  2) return 1 ;;
esac
# Since vaadin/flow#27152 (during 25.4) a definition must extend JsInvokers or
# JsSnippets, or the build leaves its JavaScript out of the bundle with a
# warning. Earlier 25.4 pre-releases (25.4.0-alpha5) have no JsInvokers and
# take a bare interface.
j_extends=""
j_invokers_import=""
if flow_has_class com/vaadin/flow/js/JsInvokers.class; then
  j_extends=" extends JsInvokers"
  j_invokers_import=$'\nimport com.vaadin.flow.js.JsInvokers;'
fi
scenario_begin "${project}: Scenario J (same-size edit of declared JavaScript in ${LIB_PROJECT})"
j_src="${LIB_DIR}src/main/java/com/example/lib/ScenarioJScript.java"
j_fqn="com.example.lib.ScenarioJScript"
j_fallbacks_inner="${BUNDLE_PREFIX}META-INF/VAADIN/config/js-string-fallbacks.json"
j_fallback_import=""
j_fallback_annotation=""
if [[ $j_fallback -eq 1 ]]; then
  j_fallback_import=$'\nimport com.vaadin.flow.js.JsStringFallback;'
  j_fallback_annotation=$'\n@JsStringFallback'
else
  echo "  Flow ${flow_version} has no @JsStringFallback: skipping the js-string-fallbacks.json check"
fi
register_cleanup "rm -f '$j_src'"
cat > "$j_src" <<EOF
package com.example.lib;

import com.vaadin.flow.js.JsDefinition;
import com.vaadin.flow.js.JsExpression;${j_invokers_import}${j_fallback_import}

// Scenario J fixture, written and removed by scripts/run-project.sh.
// The marker is edited in place to another one of the same length.
@JsDefinition${j_fallback_annotation}
public interface ScenarioJScript${j_extends} {
    @JsExpression("window.scenarioJ = 'scenario-j-marker-1';")
    void mark();
}
EOF
if [[ -n "$j_extends" ]]; then
  cp "$view" "$view.bak"
  register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
  sed -i "s#^import com.vaadin.flow.router.Route;#import ${j_fqn};\nimport com.vaadin.flow.router.Route;#" "$view"
  sed -i 's#^\(    public HelloView() {\)$#\1\n        getElement().executeJs(ScenarioJScript.class).mark();#' "$view"
  if ! grep -qF 'executeJs(ScenarioJScript.class)' "$view"; then
    fail_msg "could not add the ScenarioJScript call to ${view} (no 'public HelloView() {' line)"
    return 1
  fi
fi
# J-1 to J-3 build for the strict mode. With `off`, the default since
# vaadin/flow#28173, Flow keeps an existing prod.bundle that lacks JavaScript
# the server can send as a string, such as this fixture's, so J-3 would
# rightly not change the bundle. An older Flow ignores the property.
j_base_args=(--init-script "${script_dir}/lib-fixture-init.gradle"
  "-PlibFixtureProject=${LIB_PROJECT}")
j_args=("${j_base_args[@]}" -Pvaadin.contentSecurityPolicy=strict)

# J-1: the first build with the fixture. A new class in lib.jar moves the
# key by any measure; the marker in the chunks is the precondition that Flow
# generates JavaScript from a dependency jar at all.
run_gradle scenario-j-1.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${j_args[@]}"
assert_outcome scenario-j-1.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-j-1.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-j-marker-1"
assert_j_fallbacks
j_size=$(file_size "$LIB_JAR")
# Each step's bundle is compared with the previous step's, not with scenario
# A's baseline (the fixture alone already changes the bundle). Restored at
# the end, as CC-FRESH does.
j_saved_baseline=$BASELINE_SIG
capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

# J-2: a fresh checkout with a shared cache. Wipe the build dirs and the
# packaged bundle, edit the marker, build: the J-1 entry must not be served.
rm -rf "${BUILD_DIRS[@]}" "${MODULE_DIR}src/main/bundles"
sed -i 's/scenario-j-marker-1/scenario-j-marker-2/' "$j_src"
run_gradle scenario-j-2.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${j_args[@]}"
assert_lib_jar_size_kept J-2 "$j_size"
assert_outcome scenario-j-2.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-j-2.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-j-marker-2"
assert_j_fallbacks
capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

# J-3: a local rebuild. Keep build/, edit the marker again, build: the task
# must execute, not stay UP-TO-DATE on the J-2 output.
sed -i 's/scenario-j-marker-2/scenario-j-marker-3/' "$j_src"
run_gradle scenario-j-3.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${j_args[@]}"
assert_lib_jar_size_kept J-3 "$j_size"
assert_outcome scenario-j-3.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-j-3.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-j-marker-3"
assert_j_fallbacks

# J-4 and J-5: a bundle that `off` accepted must not reach a `strict` build,
# where a call whose JavaScript the bundle lacks throws.
if [[ $j_csp -eq 1 ]]; then
  # J-4: edit the marker and build for `off`, keeping build/ and
  # src/main/bundles. The task runs, but Flow may keep J-3's bundle. That is
  # Flow's choice, so it is not asserted; it is what gives J-5 its premise.
  sed -i 's/scenario-j-marker-3/scenario-j-marker-4/' "$j_src"
  run_gradle scenario-j-4.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${j_base_args[@]}" \
    -Pvaadin.contentSecurityPolicy=off
  assert_lib_jar_size_kept J-4 "$j_size"
  assert_outcome scenario-j-4.log "$VBF_TASK" NOT_FROM_CACHE
  assert_cc_no_problems scenario-j-4.log
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  # The mode in the archive is not checked: M-4 covers it, and a kept bundle
  # trips the same defect here.
  if [[ "$(bundle_chunks_with scenario-j-marker-4)" -ne 0 ]]; then
    warn "J-4 rebuilt the bundle although the mode is off, so J-5 only tests the cache key"
  fi

  # J-5: the same sources for `strict`. Only the mode differs from J-4.
  run_gradle scenario-j-5.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${j_args[@]}"
  assert_outcome scenario-j-5.log "$VBF_TASK" NOT_FROM_CACHE
  assert_cc_no_problems scenario-j-5.log
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_build_info_mode strict
  assert_bundle_chunks_contain "scenario-j-marker-4"
  assert_bundle_chunks_lack "scenario-j-marker-3"
  assert_j_fallbacks
fi
BASELINE_SIG=$j_saved_baseline
scenario_end
}

# J's js-string-fallbacks.json check; a no-op on a Flow without
# @JsStringFallback.
assert_j_fallbacks() {
  [[ $j_fallback -eq 1 ]] || return 0
  assert_bundle_file_contains "$ARCHIVE_GLOB" "$j_fallbacks_inner" "$j_fqn"
}

# Scenario L: a frontend file in a sibling module's jar.
#
# The same defect as J, through the older channel: a file under
# META-INF/frontend in :lib, loaded by an @JsModule on the view. Flow copies
# such files out of the jars on the classpath into the bundle, so editing one
# changes the bundle, while lib.jar's name and size (all the plugin's
# dependencyJarFingerprint sees) stay the same. H covers a jar *appearing*; L
# covers one *changing* in place, as a sibling module or a SNAPSHOT add-on
# does. Unlike J it needs no recent Flow: the fingerprint has been name+size
# since 25.2. Reproduced on 25.4-SNAPSHOT (2026-11-26).
#
# Multi-module projects only: Flow reads META-INF/frontend from jars, not from
# the app's own resources (a single-module build fails with "Failed to find
# ... in included JARs").
#
# The same three steps as J, with the same init script storing lib.jar's
# entries uncompressed:
#   L-1  add the file and the @JsModule              NOT_FROM_CACHE
#   L-2  wipe, same-length edit of the file only     NOT_FROM_CACHE
#   L-3  same-length edit again, no wipe             NOT_FROM_CACHE
# The @JsModule is added once, in L-1, so in L-2 and L-3 no class changes
# anywhere: the file is the only difference. Each step checks that its marker
# is in the chunks and the previous one is gone. No signature assertion after
# L-1: whether stats.json hashes a jar's frontend file is Flow's business, and
# the chunks are what the browser runs.
run_scenario_l() {
if [[ -z "$LIB_PROJECT" ]]; then
  return 0
fi
scenario_begin "${project}: Scenario L (same-size edit of a frontend file in ${LIB_PROJECT})"
l_dir="${LIB_DIR}src/main/resources/META-INF/frontend"
l_js="${l_dir}/scenario-l.js"
# Cleanups run LIFO: the file goes first, then the directories this scenario
# created (rmdir -p stops at the first one that is not empty).
register_cleanup "rmdir -p '$l_dir'"
mkdir -p "$l_dir"
register_cleanup "rm -f '$l_js'"
cat > "$l_js" <<'EOF'
// Scenario L fixture, written and removed by scripts/run-project.sh.
window.scenarioL = 'scenario-l-marker-1';
EOF
cp "$view" "$view.bak"
register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
sed -i 's#^import com.vaadin.flow.router.Route;#import com.vaadin.flow.component.dependency.JsModule;\nimport com.vaadin.flow.router.Route;#' "$view"
sed -i 's#^@Route("")#@JsModule("./scenario-l.js")\n@Route("")#' "$view"
l_args=(--init-script "${script_dir}/lib-fixture-init.gradle"
  "-PlibFixtureProject=${LIB_PROJECT}")

# L-1: the first build with the file. Its import reaches stats.json, so the
# signature moves off scenario A's baseline.
run_gradle scenario-l-1.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${l_args[@]}"
assert_outcome scenario-l-1.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-l-1.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_file_contains "$ARCHIVE_GLOB" "$STATS_INNER" "scenario-l"
assert_bundle_chunks_contain "scenario-l-marker-1"
l_size=$(file_size "$LIB_JAR")

# L-2: a fresh checkout with a shared cache. Wipe the build dirs and the
# packaged bundle, edit the file, build: the L-1 entry must not be served.
rm -rf "${BUILD_DIRS[@]}" "${MODULE_DIR}src/main/bundles"
sed -i 's/scenario-l-marker-1/scenario-l-marker-2/' "$l_js"
run_gradle scenario-l-2.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${l_args[@]}"
assert_lib_jar_size_kept L-2 "$l_size"
assert_outcome scenario-l-2.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-l-2.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-l-marker-2"
assert_bundle_chunks_lack "scenario-l-marker-1"

# L-3: a local rebuild. Keep build/, edit the file again, build: the task
# must execute, not stay UP-TO-DATE on the L-2 output.
sed -i 's/scenario-l-marker-2/scenario-l-marker-3/' "$l_js"
run_gradle scenario-l-3.log "$BUILD_TASK" "${AUX_TASKS[@]}" "${l_args[@]}"
assert_lib_jar_size_kept L-3 "$l_size"
assert_outcome scenario-l-3.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_no_problems scenario-l-3.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-l-marker-3"
assert_bundle_chunks_lack "scenario-l-marker-2"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end
}

# The whole cold scenario set, run once per configuration-cache pass (see the
# pass loop at the end of this file). $CC_PASS is "off" or "on"; the scenarios
# read it only through cc_on / the assert_cc_* helpers, which no-op when it is
# off — so there is exactly one copy of every scenario body, and the CC pass
# adds assertions to it rather than duplicating it.
#
# The body below is deliberately NOT indented into this function: several
# scenarios write fixture files with unquoted-terminator here-documents, whose
# closing EOF must stay at column 0.
run_cold_scenarios() {
CC_PASS=$1

# Start from a clean generated frontend state so a cold run is
# deterministic regardless of what a previous local run left behind — CI
# always runs on a fresh checkout, but locally the (gitignored) packaged
# bundle persists. Flow *reuses* an existing src/main/bundles/prod.bundle
# when it deems the frontend compatible, so a stale bundle from a prior
# scenario/run would poison scenario A's baseline (e.g. a leftover bundle
# already containing scenario F's module makes F's change a no-op). These
# dirs are all generated and gitignored; scenario A rebuilds them.
#
# src/main/frontend goes too, not just its generated/ subdirectory. The whole
# tree is gitignored, so a fresh checkout does not have it — and a leftover
# src/main/frontend/index.html is a *declared output* of vaadinBuildFrontend
# (outputProperties....frontendIndexHtml). If it is on disk without matching
# task history, Gradle marks the task non-cacheable for that build:
#
#   Non-cacheable because Gradle does not know how file
#   'src/main/frontend/index.html' was created ... [OVERLAPPING_OUTPUTS]
#
# which stores nothing, so scenario A-2's FROM-CACHE assertion then fails for
# a reason that has nothing to do with the plugin. (Observed locally after a
# run aborted mid-build; scenario R already excludes this same path from its
# relocated copy for exactly this reason.) Wiping it makes every local pass
# start in the state CI is always in.
echo "Clearing generated frontend state (frontend/, bundles/, dev-bundle/)"
rm -rf "${MODULE_DIR}src/main/frontend" "${MODULE_DIR}src/main/bundles" "${MODULE_DIR}src/main/dev-bundle"

section "${project}: Scenario A (cold-cache restore)"
# Both builds STORE rather than reuse, and correctly so: the requested task set
# is part of an entry's identity, so `clean build ...` and `build ...` are two
# different entries. cc_reset makes the first a genuine store even when a
# previous run or pass left entries behind.
cc_reset
run_gradle scenario-a-1.log clean "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-a-1.log "$VBF_TASK" SUCCESS
assert_cc_stored scenario-a-1.log
assert_cc_no_problems scenario-a-1.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
# The pristine build defines the baseline every other scenario compares
# its produced bundle against.
capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

rm -rf "${BUILD_DIRS[@]}"
run_gradle scenario-a-2.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-a-2.log "$VBF_TASK" FROM-CACHE
assert_cc_stored scenario-a-2.log
assert_cc_no_problems scenario-a-2.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"

scenario_begin "${project}: Scenario I (repeat build with no changes)"
# Two identical consecutive builds. scenario_begin has wiped every module's
# build/, so the first build starts from the same state as a fresh
# checkout — in particular a multi-module project's sibling jar does not
# exist yet when :vaadinBuildFrontend's inputs are snapshotted. The second
# build changes nothing, so it must be UP-TO-DATE.
#
# That is the invariant vaadin/flow#25387 breaks: the Flow plugin folds the
# runtime classpath's dependency jars into a scalar @Input via a provider
# that does not carry the file collection's task dependencies, so the value
# is computed before the sibling jar exists and flips once it does. The task
# then re-runs under a second cache key even though nothing changed —
# reported as SUCCESS, or as FROM-CACHE when that second key is already in
# the cache. UP-TO-DATE is the only correct outcome.
#
# The bug only surfaces under the configuration cache — measured against Vaadin
# 25.2.6, without it the repeat build is UP-TO-DATE even on the broken plugin —
# which is why this scenario is the centrepiece of the CC pass and only a cheap
# sanity check in the CC-off pass. In the CC pass Gradle names the invalidating
# input itself ("cannot be reused because file 'lib/build/libs/lib.jar' has
# changed"), pointing straight at the cause.
#
# cc_reset before the first build is load-bearing, not hygiene: if build 1
# reused the entry scenario A left behind, the dependency-jar fingerprint would
# never be recomputed — the task graph would simply be deserialized — and the
# bug would be masked rather than exposed.
cc_reset
run_gradle scenario-i-1.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_cc_stored scenario-i-1.log
assert_cc_no_problems scenario-i-1.log
run_gradle scenario-i-2.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-i-2.log "$VBF_TASK" UP-TO-DATE
# The archive task too: it takes flow-build-info.json from outside its declared
# inputs, so a plugin change there can make every repeat build repackage.
assert_archive_up_to_date scenario-i-2.log
assert_cc_reused scenario-i-2.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario B (add test class)"
added_test="${MODULE_DIR}src/test/java/com/example/AddedTest.java"
mkdir -p "$(dirname "$added_test")"
# Register undo before creating the file so an aborted run still
# leaves the working tree clean (EXIT trap → flush_cleanups).
register_cleanup "rm -f '$added_test'"
cat > "$added_test" <<'EOF'
package com.example;

import org.junit.jupiter.api.Test;

public class AddedTest {
    @Test
    public void shouldCompile() {
    }
}
EOF
run_gradle scenario-b.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-b.log "$VBF_TASK" FROM-CACHE
assert_cc_reused scenario-b.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario C (edit resource)"
# Use messages.properties — a resource file that is NOT declared as an
# input of vaadinBuildFrontend. (application.properties is declared as an
# @InputFile with content sensitivity, so editing it would correctly
# invalidate the cache and is not a useful negative case here.)
resource="${MODULE_DIR}src/main/resources/messages.properties"
cp "$resource" "$resource.bak"
# Register restore before the destructive edit so an aborted run
# still leaves the working tree clean (EXIT trap → flush_cleanups).
register_cleanup "[[ -f '$resource.bak' ]] && mv '$resource.bak' '$resource'"
echo "# scenario C marker $(date -u +%s)" >> "$resource"
run_gradle scenario-c.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-c.log "$VBF_TASK" FROM-CACHE
assert_cc_reused scenario-c.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario D (modify @Route Java)"
cp "$view" "$view.bak"
# Register restore before the destructive edit so an aborted run
# still leaves the working tree clean (EXIT trap → flush_cleanups).
register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
# Edit the heading literal so bytecode changes. The heading is rendered
# server-side, so the frontend bundle is byte-identical — hence
# NOT_FROM_CACHE (bytecode is a cache input) but signature unchanged.
sed -i 's/Hello, Vaadin!/Hello, Vaadin (edited)!/' "$view"
run_gradle scenario-d.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-d.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_reused scenario-d.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario E (comment-only Java edit)"
cp "$view" "$view.bak"
register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
# Append a comment AFTER the final closing brace: no code line numbers
# shift, so javac emits byte-identical bytecode. A cache key that keys on
# source text or timestamps (rather than normalized compiled output)
# would wrongly miss here; a correct one still hits.
printf '\n// scenario E: comment-only edit — must not invalidate the bundle\n' >> "$view"
run_gradle scenario-e.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-e.log "$VBF_TASK" FROM-CACHE
assert_cc_reused scenario-e.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario F (add @JsModule to a view)"
# A project-local frontend module referenced from a scanned @Route view.
# This genuinely changes the bundle, so it must miss the cache and the
# new module must appear in the produced bundle's stats.json.
marker_js="${MODULE_DIR}src/main/frontend/marker-widget.js"
mkdir -p "$(dirname "$marker_js")"
register_cleanup "rm -f '$marker_js'"
cat > "$marker_js" <<'EOF'
// scenario F: project frontend module pulled in by @JsModule
export const markerWidget = 'marker-widget';
EOF
cp "$view" "$view.bak"
register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
sed -i 's#^import com.vaadin.flow.router.Route;#import com.vaadin.flow.component.dependency.JsModule;\nimport com.vaadin.flow.router.Route;#' "$view"
sed -i 's#^@Route("")#@JsModule("./marker-widget.js")\n@Route("")#' "$view"
run_gradle scenario-f.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-f.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_reused scenario-f.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_file_contains "$ARCHIVE_GLOB" "$STATS_INNER" "marker-widget"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

scenario_begin "${project}: Scenario G (edit frontend/index.html)"
# index.html is the app-shell template and a declared frontend input.
# Editing it must miss the cache and the edit must reach the built
# webapp/index.html (proving the produced bundle, not a stale one).
# Flow does NOT auto-generate this file (only frontend/generated/), so it
# is a user-owned file that may be absent; seed the canonical template
# when missing. Creating a user app shell where there was none is itself
# a genuine frontend-input change, so the assertion holds either way.
idx="${MODULE_DIR}src/main/frontend/index.html"
mkdir -p "$(dirname "$idx")"
if [[ -f "$idx" ]]; then
  cp "$idx" "$idx.bak"
  register_cleanup "[[ -f '$idx.bak' ]] && mv '$idx.bak' '$idx'"
else
  register_cleanup "rm -f '$idx'"
  cat > "$idx" <<'HTML'
<!DOCTYPE html>
<html>
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
</head>
<body>
  <!-- This outlet div is where the views are rendered -->
  <div id="outlet"></div>
</body>
</html>
HTML
fi
g_marker="scenario-g-marker-$(date -u +%s)"
sed -i "s#</head>#  <meta name=\"${g_marker}\" content=\"1\" />\n</head>#" "$idx"
run_gradle scenario-g.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-g.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_reused scenario-g.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_file_contains "$ARCHIVE_GLOB" "$INDEX_INNER" "$g_marker"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end

# Scenario K: rebuild after a frontend change, without a clean.
#
# Every other scenario but J-3 starts from a wiped build dir and a deleted
# src/main/bundles, so Vite never runs twice in the same tree and an archive
# always holds one set of chunks. K is the one built to rebuild over an earlier
# build, which is what a developer does all day.
#
# The guarded defect (vaadin/flow#26863, fixed by vaadin/flow#26864): Vite does
# not empty its output folder in a production build, and chunk names carry a
# content hash, so each rebuild added a set of chunks next to the old ones.
# They reached the archive and src/main/bundles/prod.bundle, which `clean` does
# not touch, so they also survived a clean build. Flow's own functional test
# covers one plain project and stops at the output folder; K checks the archive
# of every packaging shape here, both configuration-cache passes, and the
# published platform plugin.
#
# K-3 then wipes the build dirs (not src/main/bundles) and must restore K-2's
# output FROM-CACHE with still one set of chunks: deleting the old chunks inside
# the task must not have changed what the cache stores.
#
# K runs on every Flow version and fails on one without the fix (25.4.0-alpha5
# and earlier, 25.3.7 and earlier when this was written). It is a function
# because it runs late in both passes, after H, R, S and CC-FRESH and just
# before J: a red scenario aborts the pass under `set -e`, and on those
# versions it must not hide the scenarios behind it.
run_scenario_k() {
scenario_begin "${project}: Scenario K (rebuild after a frontend change, without clean)"
k_js="${MODULE_DIR}src/main/frontend/scenario-k.js"
mkdir -p "$(dirname "$k_js")"
register_cleanup "rm -f '$k_js'"
cat > "$k_js" <<'EOF'
// scenario K: edited between two builds that do not clean in between
window.scenarioK = 'scenario-k-marker-1';
EOF
cp "$view" "$view.bak"
register_cleanup "[[ -f '$view.bak' ]] && mv '$view.bak' '$view'"
sed -i 's#^import com.vaadin.flow.router.Route;#import com.vaadin.flow.component.dependency.JsModule;\nimport com.vaadin.flow.router.Route;#' "$view"
sed -i 's#^@Route("")#@JsModule("./scenario-k.js")\n@Route("")#' "$view"

# K-1: the build to rebuild over. K runs late, so whether the entry it finds is
# reusable depends on the scenario before it: after H, Gradle discards it because
# H's init script "has been removed". cc_reset makes K-1 a store whatever ran
# before; K-2 and K-3 must then reuse that entry.
cc_reset
run_gradle scenario-k-1.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-k-1.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_stored scenario-k-1.log
assert_cc_no_problems scenario-k-1.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-k-marker-1"
k_saved_baseline=$BASELINE_SIG
capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

# K-2: change the module and rebuild, keeping build/ and src/main/bundles.
sed -i 's/scenario-k-marker-1/scenario-k-marker-2/' "$k_js"
run_gradle scenario-k-2.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-k-2.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_reused scenario-k-2.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_contain "scenario-k-marker-2"
assert_bundle_chunks_lack "scenario-k-marker-1"
assert_single_chunk_set "${MODULE_DIR}src/main/bundles/prod.bundle" \
  "webapp/VAADIN/build/" "src/main/bundles/prod.bundle"
capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

# K-3: wipe the build dirs only, and restore K-2's output from the cache.
rm -rf "${BUILD_DIRS[@]}"
run_gradle scenario-k-3.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-k-3.log "$VBF_TASK" FROM-CACHE
assert_cc_reused scenario-k-3.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_chunks_lack "scenario-k-marker-1"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
BASELINE_SIG=$k_saved_baseline
scenario_end
}

# Scenario M: the contentSecurityPolicy build setting (vaadin/flow#28173).
#
# The mode (off, warn, strict) ends up in the archive's flow-build-info.json,
# and the application runs with it in production. So it must be part of the
# cache key: without it, a build for `strict` could be served the archive of a
# build for `off`. The bundle can be the same for both, and stats.json does not
# record the mode, so only the build info tells such archives apart.
#
#   M-1  wipe, build with -Pvaadin.contentSecurityPolicy=strict  NOT_FROM_CACHE
#   M-2  wipe, the same build                                    FROM-CACHE
#   M-3  wipe, strict set in the vaadin extension                FROM-CACHE
#   M-4  no wipe, without the setting                            FROM-CACHE
#
# M-3 must hit M-1's entry: the property and the extension are two ways to set
# one input. M-4 goes back to the default over a `strict` build dir and must
# get scenario A's output back, all the way into the archive.
#
# The guard for vaadin/flow#28178, fixed by vaadin/flow#28180: green on Flow main
# since 36e72030, red only on a Flow with the setting but without the fix. There
# the task restores the right build info, but the archive task stays UP-TO-DATE
# and keeps the old mode (M-4). The plugin copies flow-build-info.json in from
# the archive task's doFirst and deletes it after the build, so Gradle did not
# see it as an input. It shows only when the bundle itself is unchanged, as
# here; otherwise the archive is rebuilt anyway. shaded-jar failed already at
# M-1, after a wipe, in the CC-off pass (its CC pass could be green, through the
# race noted at ARCHIVE_CC_RACE): shadowJar is cacheable, so it restored the
# archive of the `off` build FROM-CACHE. M runs last, and M-4 last in it, so
# that a failure hides nothing else.
#
# In the CC pass a changed mode must store a new entry (the property is an
# input of the configuration) and a repeated one must reuse it.
run_scenario_m() {
m_probe=0
flow_has_csp_build_setting || m_probe=$?
case $m_probe in
  1) section "${project}: Scenario M skipped (Flow ${flow_version} has no contentSecurityPolicy build setting)"
     return 0 ;;
  2) return 1 ;;
esac
scenario_begin "${project}: Scenario M (contentSecurityPolicy build setting)"
run_gradle scenario-m-1.log "$BUILD_TASK" "${AUX_TASKS[@]}" -Pvaadin.contentSecurityPolicy=strict
assert_outcome scenario-m-1.log "$VBF_TASK" NOT_FROM_CACHE
assert_cc_stored scenario-m-1.log
assert_m_archive scenario-m-1.log strict

rm -rf "${BUILD_DIRS[@]}" "${MODULE_DIR}src/main/bundles"
run_gradle scenario-m-2.log "$BUILD_TASK" "${AUX_TASKS[@]}" -Pvaadin.contentSecurityPolicy=strict
assert_outcome scenario-m-2.log "$VBF_TASK" FROM-CACHE
assert_cc_reused scenario-m-2.log
assert_m_archive scenario-m-2.log strict

rm -rf "${BUILD_DIRS[@]}" "${MODULE_DIR}src/main/bundles"
run_gradle scenario-m-3.log "$BUILD_TASK" "${AUX_TASKS[@]}" \
  --init-script "${script_dir}/csp-init.gradle" -PcspExtensionMode=strict
assert_outcome scenario-m-3.log "$VBF_TASK" FROM-CACHE
assert_cc_stored scenario-m-3.log
assert_m_archive scenario-m-3.log strict

run_gradle scenario-m-4.log "$BUILD_TASK" "${AUX_TASKS[@]}"
assert_outcome scenario-m-4.log "$VBF_TASK" FROM-CACHE
assert_cc_stored scenario-m-4.log
assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_m_archive scenario-m-4.log off
scenario_end
}

# The checks every step of M shares: <log> <expected mode>.
assert_m_archive() {
  assert_cc_no_problems "$1"
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_build_info_mode "$2"
  assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
  assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
}

# Scenario H lives in a function because the two passes run it at different
# points: in its natural place for the CC-off pass, but LAST in the CC pass.
#
# The reason is that on a plugin carrying the configuration-cache
# serialization defect below, H does not merely fail an assertion — the Gradle
# build itself fails, which under `set -e` ends the pass and would take
# scenario R and CC-FRESH down with it. A known-red scenario must not mask the
# ones after it, so in the CC pass it runs once everything else has reported.
#
# Scenario S is the minimal reproducer of that same defect (a contentless jar
# as a `files(...)` dependency) and runs earlier in the CC pass, so on a broken
# plugin the pass reports there — on the scenario whose only variable is the
# dependency's shape — rather than here, where the jar also carries a frontend
# module and a red result has two possible readings.
#
# The defect: with a file-based (`files(...)`) dependency on the classpath,
# GradlePluginAdapter.classFinderClasspath becomes a *filtered* FileCollection
# whose filter is a Java lambda, and Gradle cannot serialize that into the
# entry — "Configuration cache state could not be cached: ... field
# `classFinderClasspath` of `com.vaadin.flow.gradle.GradlePluginAdapter` ...",
# then "Configuration cache entry discarded due to serialization error".
# Reproduced on published Vaadin 25.2.6 and on Flow 25.3-SNAPSHOT, in both
# single- and multi-module projects, and whether the dependency is declared in
# build.gradle or injected by an init script. The same dependency added as a
# Maven coordinate stores cleanly, so it is the file-based form that triggers
# it, not the declaration style or the act of adding a dependency.
run_scenario_h() {
scenario_begin "${project}: Scenario H (add-on dependency with frontend resources)"
# A frontend resource carried by a dependency jar. The add-on ships a
# @Route view (discovered classpath-wide) whose @JsModule stages
# demo-addon-marker.js — with no change to the project's own sources, so
# this isolates "a dependency's frontend is a cache input" from any
# main-classpath bytecode change. Injected via an init script so no
# project build.gradle is edited (keeps the scenario uniform).
build_addon_jar
addon_jar="${repo_root}/fixtures/demo-addon/build/libs/demo-addon.jar"
run_gradle scenario-h.log "$BUILD_TASK" "${AUX_TASKS[@]}" \
  --init-script "${script_dir}/addon-init.gradle" -PdemoAddonJar="$addon_jar"
assert_outcome scenario-h.log "$VBF_TASK" NOT_FROM_CACHE
# STORED, not reused: the init script and the extra -P property change the
# build logic, so a fresh entry is the correct outcome here.
assert_cc_stored scenario-h.log
assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_signature_differs "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
assert_bundle_file_contains "$ARCHIVE_GLOB" "$STATS_INNER" "demo-addon-marker"
assert_archive_lacks_vaadin_staging "$SOURCES_JAR"
assert_archive_lacks_vaadin_staging "$JAVADOC_JAR"
scenario_end
}

# CC-off pass: H in its natural position, before R.
if ! cc_on; then
  run_scenario_h
fi

section "${project}: Scenario R (relocatability — build at a different path)"
# The whole point of a *shared* build cache is reuse across checkouts at
# different absolute paths. Build a copy of the project at a fresh path
# against the SAME cache: a path-independent cache key yields FROM-CACHE;
# a key that leaked an absolute path would miss here.
reloc_dir=$(mktemp -d "${TMPDIR:-/tmp}/reloc-${project}-XXXXXX")
register_cleanup "rm -rf '$reloc_dir'"
# Copy with tar --dereference so the platform mirrors' top-level symlinks
# (src, gradle, gradlew) become real files — a fully independent tree at a
# new absolute path. Exclude node_modules (its .bin holds broken/circular
# symlinks that --dereference would choke on) and the stale build/.gradle
# state, so the relocated build can only avoid re-execution via the
# *shared* build cache.
#
# Also exclude the generated frontend surface (all gitignored: the whole
# src/main/frontend tree, src/main/bundles, src/main/dev-bundle). A fresh
# git checkout — what this scenario emulates — has none of these; the build
# regenerates them. Copying them in instead produces pre-existing output
# files at a checkout with no .gradle history, which Gradle flags as
# OVERLAPPING_OUTPUTS ("does not know how file src/main/frontend/index.html
# was created") and marks :vaadinBuildFrontend non-cacheable — a false
# failure that masks the actual path-dependent-cache-key bug R exists to
# catch. Dropping them lets R isolate that one bug.
# Excludes are derived from the per-project parameters so they land on
# the right module: node_modules and the generated frontend live in the
# Vaadin module ($MODULE_DIR), and a multi-module project has one build
# dir per module ($BUILD_DIRS).
tar_excludes=(--exclude=./.gradle "--exclude=./${MODULE_DIR}node_modules")
for bd in "${BUILD_DIRS[@]}"; do
  tar_excludes+=("--exclude=./${bd}")
done
tar_excludes+=(
  "--exclude=./${MODULE_DIR}src/main/frontend"
  "--exclude=./${MODULE_DIR}src/main/bundles"
  "--exclude=./${MODULE_DIR}src/main/dev-bundle"
)
tar -cf - --dereference "${tar_excludes[@]}" -C . . | tar -xf - -C "$reloc_dir"
chmod +x "$reloc_dir/gradlew" 2>/dev/null || true
# R is the one scenario whose builds run in a subshell (to scope the cd into
# the relocated copy), so run_gradle's LAST_LOG never reaches the shell that
# writes the run report. Name R's first log here, or a failure inside the
# subshell would be reported against whatever the previous scenario logged.
LAST_LOG=scenario-r.log
(
  cd "$reloc_dir"
  # The copy excludes ./.gradle, so this tree has no configuration-cache entry
  # of its own and must store a fresh one.
  run_gradle "${project_dir}/scenario-r.log" clean "$BUILD_TASK"
  assert_outcome "${project_dir}/scenario-r.log" "$VBF_TASK" FROM-CACHE
  assert_cc_stored "${project_dir}/scenario-r.log"
  assert_cc_no_problems "${project_dir}/scenario-r.log"
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

  # Scenario I's invariant, seen from the cache *consumer* side: the first
  # build here restored outputs from the shared cache, so an immediate
  # identical build must be UP-TO-DATE.
  #
  # It STORES rather than reuses, and that is correct: the requested task set is
  # part of a configuration-cache entry's identity, and this build asks for
  # "$BUILD_TASK" where the one above asked for "clean $BUILD_TASK" (verified —
  # Gradle reports "no cached configuration is available for tasks: build ..."
  # even with an entry for "clean build ..." on disk). So scenario R guards that
  # a relocated tree stores a clean entry; the reuse invariant is scenario I's
  # and B–G's job.
  run_gradle "${project_dir}/scenario-r2.log" "$BUILD_TASK"
  assert_outcome "${project_dir}/scenario-r2.log" "$VBF_TASK" UP-TO-DATE
  assert_cc_stored "${project_dir}/scenario-r2.log"
  assert_cc_no_problems "${project_dir}/scenario-r2.log"
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
)

# Scenarios S and CC-FRESH run in the CC pass only: with the configuration
# cache off there is no entry to store or reuse, so neither would assert
# anything (CC-FRESH would be a slower scenario A, S a slower scenario H).
#
# S goes first, deliberately. Under `set -e` any red scenario aborts the pass
# and hides the ones behind it, so the order here is by cost and severity: S is
# a single build guarding a defect that breaks the *build* outright for anyone
# with a local jar on their classpath, where CC-FRESH spends two builds (one a
# full frontend regeneration) on a wasted reconfiguration. The
# cheap, severe one reports first.
if cc_on; then
  scenario_begin "${project}: Scenario S (file-based dependency: entry must still store)"
  # A `files(...)` dependency must not make :vaadinBuildFrontend
  # unserializable.
  #
  # The defect it guards (see run_scenario_h for the full bean chain): a
  # file-based dependency turns GradlePluginAdapter.classFinderClasspath into
  # a filtered FileCollection whose filter is a Java lambda, which Gradle
  # cannot write into the entry — "Configuration cache state could not be
  # cached: ... field `classFinderClasspath` of `GradlePluginAdapter` ...",
  # then "Configuration cache entry discarded due to serialization error".
  # The build FAILS; it does not degrade.
  #
  # Why this exists next to H, which trips the same defect: H's jar carries a
  # @Route view with a @JsModule, and H's job is "a dependency's frontend is a
  # cache input". It catches the serialization defect only as a side effect,
  # so a red H is two hypotheses. S's jar contains one text file — no classes,
  # no frontend — so a red S has exactly one reading, and the rest of the pass
  # (which declares no file dependencies) is the control.
  build_marker_jar
  # The store step is the failure point, so the premise is "no reusable entry":
  # Gradle skips storing when it can reuse, and then the failure never happens.
  # The init script and the extra -P property would force a fresh entry anyway;
  # cc_reset makes that unconditional rather than incidental.
  cc_reset
  # The exit code is deliberately tolerated so the verdict comes from
  # assert_cc_stored instead of from `set -e`: the helper prints "expected
  # configuration cache entry STORED, got: Configuration cache entry discarded
  # due to serialization error" followed by the log's configuration-cache
  # lines, which name `classFinderClasspath` outright. Aborting on the bare
  # exit code would report only "gradle exited 1".
  run_gradle scenario-s.log "$BUILD_TASK" \
    --init-script "${script_dir}/file-dep-init.gradle" -PfileDepJar="$MARKER_JAR" || true
  assert_cc_stored scenario-s.log
  assert_cc_no_problems scenario-s.log
  # Nothing else is asserted, and that is the point. Whether the added
  # classpath entry moves the build-cache key is H's question; the jar carries
  # nothing that could change the bundle; and on a broken plugin the build dies
  # at configuration time, so there is no archive to inspect anyway.
  scenario_end

  scenario_begin "${project}: Scenario CC-FRESH (fresh checkout: store then reuse)"
  # The state a CI runner is always in and a local run almost never is:
  # .gitignore ignores **/src/main/frontend/ entirely (nothing under it is
  # tracked), so on a fresh checkout that directory does not exist and the first
  # build creates it. If the Flow plugin probes it while the task graph is being
  # configured, Gradle records a file-system-check input on a path that did not
  # exist, and the very next build invalidates with
  #   Calculating task graph as configuration cache cannot be reused because
  #   the file system entry '<module>/src/main/frontend' has been created.
  #
  # scenario_begin has already wiped the build dirs and the packaged bundles;
  # add the generated frontend surface and every stored entry so build 1 sees
  # exactly what CI sees. Everything removed here is generated and gitignored,
  # so there is nothing to register a cleanup for — build 1 regenerates it.
  cc_reset
  rm -rf "${MODULE_DIR}src/main/frontend"

  # Build 1 regenerates the frontend surface from scratch, so its bundle may
  # legitimately differ from scenario A's baseline (Flow regenerates the app
  # shell). Compare build 2 against build 1 instead, then restore the pass-wide
  # baseline for anything that runs after this scenario.
  #
  # No outcome assertion on build 1: the build cache is already warm from the
  # earlier scenarios, so both SUCCESS and FROM-CACHE are correct here. Scenario
  # I sets the same precedent.
  ccfresh_saved_baseline=$BASELINE_SIG
  run_gradle scenario-cc-fresh-1.log "$BUILD_TASK" "${AUX_TASKS[@]}"
  assert_cc_stored scenario-cc-fresh-1.log
  assert_cc_no_problems scenario-cc-fresh-1.log
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  capture_baseline_signature "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"

  run_gradle scenario-cc-fresh-2.log "$BUILD_TASK" "${AUX_TASKS[@]}"
  # Not assert_cc_reused: on a project with a CC_REUSE_EXEMPT this scenario
  # cannot measure its own invariant. Gradle prints exactly ONE invalidation
  # reason, and the exempt one wins here — measured on spring-boot-jar
  # (2026-08-29), build 2 reports "the file system entry
  # 'build/classes/java/main' has been created" and never mentions
  # src/main/frontend, although build 1's configuration-cache report lists
  # BOTH probes as inputs (./src/main/frontend, ./src/main/frontend/index.ts,
  # build/classes/java/main). Letting the exemption swallow it would turn a
  # measurement that cannot be made into a green scenario. The other projects
  # carry this guard; here we say so out loud.
  #
  # Materializing build/ first to stabilise the exempt probe does NOT work:
  # with build/ intact :vaadinBuildFrontend is UP-TO-DATE, so nothing recreates
  # src/main/frontend and the reuse is vacuous. The wiped build/ is the premise.
  if [[ -n "$CC_REUSE_EXEMPT" ]]; then
    warn "CC-FRESH inconclusive here: the exempt reason (${CC_REUSE_EXEMPT}) masks the frontend probe in Gradle's one-reason report"
  else
    assert_cc_reused scenario-cc-fresh-2.log
  fi
  assert_outcome scenario-cc-fresh-2.log "$VBF_TASK" UP-TO-DATE
  assert_archive_has_bundle "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  assert_signature_same "$ARCHIVE_GLOB" "$BUNDLE_PREFIX"
  BASELINE_SIG=$ccfresh_saved_baseline
  scenario_end

  # CC pass: scenario H runs last, so that its known configuration-cache
  # serialization failure (see run_scenario_h) cannot abort the pass before R
  # and CC-FRESH have reported. Everything above has already run at this point.
  run_scenario_h
fi

# Both passes: scenario K runs late, because it is red on every Flow version
# without vaadin/flow#26864 (see run_scenario_k).
run_scenario_k

# Scenario J runs after K in both passes: it is red on every Flow plugin that
# fingerprints sibling jars by name and size, i.e. without vaadin/flow#27449
# (on main and 25.4), and a red scenario must not hide the ones after it. It
# goes after K rather than before: J first would hide K on all of those, while K
# first hides J only on a Flow without vaadin/flow#26864, where J-3's
# one-set-of-chunks check would fail too.
run_scenario_j

# Scenario L runs after J. They are red for the same cause, so whichever runs
# first reports it: on Flow 25.4+ that is J, and on an older Flow, where J is
# skipped, L. J first also lets J-1, including its js-string-fallbacks.json
# check, run on a plugin that still has the defect.
run_scenario_l

# Scenario M runs last: on a Flow with the setting but without
# vaadin/flow#28180 it is red (see run_scenario_m).
run_scenario_m
}

#---------------------------------------------------------------------
# Pass loop. The configuration cache is a *mode*, not a separate feature: it
# changes WHEN a task's inputs are computed, and therefore what ends up in its
# build-cache key. vaadin/flow#25387 is exactly that — a build-cache key bug
# invisible with the configuration cache off — so the same scenarios are run
# under both settings and the contrast is the diagnosis. A configuration-time
# input shows up as a red CC pass against a green CC-off pass, and Gradle names
# the offending path in the log.
#
# Each pass re-wipes the shared build cache: scenario A asserts SUCCESS against
# a cold cache, so a second pass over the same scenarios has to start cold too.
#---------------------------------------------------------------------
case "$CC_MODE" in
  off)  cc_passes=(off) ;;
  on)   cc_passes=(on) ;;
  both) cc_passes=(off on) ;;
esac

for cc_pass in "${cc_passes[@]}"; do
  if [[ "$cc_pass" == "on" && "$CC_COMPATIBLE" -ne 1 ]]; then
    section "${project}: configuration-cache pass skipped (CC_COMPATIBLE=0)"
    continue
  fi
  if [[ ${#cc_passes[@]} -gt 1 ]]; then
    section "${project}: ===== configuration cache: ${cc_pass} ====="
  fi
  if [[ "$cc_pass" == "on" ]]; then
    CC_FLAG=("${CC_FLAG_ON[@]}")
  else
    CC_FLAG=(--no-configuration-cache)
  fi
  wipe_build_cache
  cc_reset
  run_cold_scenarios "$cc_pass"
done

success_banner "${project}: all scenarios passed"
