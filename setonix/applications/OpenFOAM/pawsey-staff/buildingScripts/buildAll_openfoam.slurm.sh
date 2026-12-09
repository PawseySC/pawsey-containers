#!/bin/bash -l
#SBATCH --job-name=buildAll_openfoam
#SBATCH --nodes=1
#SBATCH --ntasks=16
#SBATCH --time=24:00:00

# =============================================================================
# OpenFOAM multi-image build and test orchestrator
# =============================================================================
#
# Purpose
# -------
# Build, validate, and test a selected set of OpenFOAM container recipes in one
# Slurm allocation. Workflows that build, read, or test a Podman image require the
# Setonix Podman node. Existing-SIF-only testing does not require Podman. Recipe
# failures are isolated so later selected versions are still attempted.
#
# Execution layers and option prefixes
# ------------------------------------
# This script controls two distinct execution layers:
#
#   building-* options
#       Configure SIF creation performed synchronously inside this main Slurm job.
#       They do not affect later validation or functional testing.
#
#   testing-* options
#       Configure every Singularity-based validation/test of the resulting SIF
#       and the separate compile/tutorial jobs submitted by the test launchers.
#       The testing partition and reservation apply only to those child Slurm jobs,
#       not to this main build allocation.
#
# Main Slurm allocation
# ---------------------
# This script intentionally does not fix a partition or node in #SBATCH directives.
# Select the main allocation with sbatch according to the effective stage matrix.
#
# Workflows that build, read, or test a Podman image require the Podman node:
#
#   sbatch --partition=podman --nodelist=setonix-podman02 \
#      buildAll_openfoam.slurm.sh [script options]
#
# Existing-SIF-only testing can run in a suitable work reservation:
#
#   sbatch --partition=work --reservation=<reservation> \
#      buildAll_openfoam.slurm.sh --tests-only \
#      --workflow singularity-only [other script options]
#
# The --testing-partition and --testing-reservation options configure only the
# separate compile/tutorial jobs submitted later. They never select this main job.
#
# Normal workflow
# ---------------
# For every selected recipe, the script:
#   1. Cleans and validates the Podman build node.
#   2. Builds the Podman image.
#   3. Creates the SIF with --building-singularity-module.
#   4. Runs Podman validation and basic tests.
#   5. Runs SIF validation and basic tests with --testing-singularity-module.
#   6. Submits compile and tutorial tests with the configured testing partition,
#      reservation, and Singularity module. Submission success is not job success.
#
# Tests-only workflow
# -------------------
# With --tests-only, build stages are disabled within the selected workflow scope.
# The default full scope tests both existing images; container-only tests only the
# existing Podman image; singularity-only tests only the existing SIF. A building
# module override is rejected whenever the effective matrix does not build a SIF.
#
# Per-invocation recipe selection
# -------------------------------
# By default, only buildMatrix is processed. Optional variant configurations
# in additionalBuildMatrix are appended only with --include-additional-builds.
# --only-directories filters all selected rows without deduplicating them.
# --build-entry instead supplies explicit rows and cannot be combined with the
# additional matrix or directory filter.
# Overrides apply in order: recipe defaults, buildArguments, command-line
# --build-arg, then row overrides. Builders validate recipe-specific eligibility.
# Result files and status entries belong to individual rows, not directories.
#
# Failure model
# -------------
# A failed stage skips the remaining stages for that recipe. Processing continues
# with the next selected recipe. The final process status is nonzero if any recipe
# failed, making the workflow suitable for automation and monitoring.
#
# Note: This script was originally designed by Alexis Espinosa at Pawsey
# Supercomputing Research Centre and built with the aid of M365 Copilot
# (GPT 5.6). This script has been fully reviewed and tested by Alexis Espinosa.
# =============================================================================

# Fail on unhandled command errors, unset variables, and failed pipeline stages.
# Expected per-recipe failures are caught explicitly so processing can continue.
set -euo pipefail

# =============================================================================
# Command-line mode
# =============================================================================
# Build-and-test mode is the default. Tests-only mode must be requested explicitly
# for each submission and cannot be enabled implicitly through the environment.
workflow="full"
workflowSpecified=false
sourceImageRefFile=""
testsOnly=false

# Keep command-line selection and shared overrides separate from configured rows.
onlyDirectoriesInput=""
commandLineEntries=()
commandLineBuildArguments=()
includeAdditionalBuilds=false

# Building and testing settings are intentionally separate. This permits, for
# example, creating a SIF with one Singularity release and validating it with
# another without changing the main Slurm allocation.
buildingSingularityModule="singularity/4.3.5-mpi"
buildingSingularityModuleSpecified=false
testingSingularityModule="singularity/4.3.5-mpi"
testingPartition="work"
testingReservation=""

usage() {
    cat <<USAGE
Usage:
  sbatch $(basename "$0") [options]
  $(basename "$0") [options]

Recipe and mode options:
  --image-ref-file PATH
      In singularity-only mode for one recipe, read an existing build result.

  --workflow <mode>
      Select the participating image types. Default: full

      full
          Podman image and Singularity SIF participate.

      container-only
          Only the Podman image participates. Singularity tests and functional
          compile/tutorial submissions are skipped.

      singularity-only
          Only the Singularity SIF participates. Podman validation/basic tests are
          skipped. Without --tests-only, the SIF is built from the existing
          Podman image before Singularity tests and functional submissions.

  --tests-only
      Disable every build stage within the selected workflow. If --workflow is
      omitted, this means full-scope testing of the existing Podman image and SIF.
      This modifier may be combined with --workflow container-only or
      --workflow singularity-only.

  --only-directories <list>
        Filter selected matrix rows by directory, retaining all matching entries
        in order. Additional rows are included only when explicitly enabled.
  --include-additional-builds
        Append additionalBuildMatrix after buildMatrix before directory filtering.
        Incompatible with --build-entry; may be specified only once.
  --build-entry 'RECIPE|NAME=VALUE|...'
      Replace the configured matrix with the supplied rows. Repeat for multiple
      rows. Do not combine with --only-directories. Quote the whole row; pipe
      characters are reserved as field separators.
  --build-arg NAME=VALUE
      Apply an override to every selected row. Repeat as needed. Command-line
      values override buildArguments; row values override both. A value may be empty.
      Overrides are not supported with --tests-only or an explicit --image-ref-file.

Building option:
  --building-singularity-module <module>
      Singularity module passed to openfoamSingularityBuild.sh for SIF creation.
      Default: singularity/4.3.5-mpi
      Used only by full and singularity-only workflows.

Testing options:
  --testing-singularity-module <module>
      Singularity module used for local SIF validation/basic tests and passed to
      both functional-test launchers.
      Default: singularity/4.3.5-mpi

  --testing-partition <name>
      Partition used by the separately submitted compile and tutorial jobs.
      Default: work

  --testing-reservation <name>
      Optional reservation used by the separately submitted compile and tutorial
      jobs. The option is omitted from launcher calls when no value is supplied.
      Default: none

General:
  --help, -h
      Show this help message and exit.

Exit status: 0 if all selected synchronous stages succeed; 1 on error.

Examples:
  $(basename "$0") --workflow full \
      --build-entry 'openfoam/v2606' \
      --build-entry 'openfoam/v2606|OF_DEVELOPMENT_BRANCH_TAG=DEV'
    $(basename "$0") --only-directories openfoam/v2606 --include-additional-builds

  sbatch --partition=podman --nodelist=setonix-podman02 $(basename "$0") \
      --only-directories openfoam/v2412,openfoam-org/12 \
      --building-singularity-module singularity/4.3.5-mpi \
      --testing-singularity-module singularity/4.3.5-other \
      --testing-partition work \
      --testing-reservation PAWSEY_CPE26.03_CPU_TESTING

  sbatch --partition=work --reservation=PAWSEY_CPE26.03_CPU_TESTING $(basename "$0") \
      --tests-only \
      --only-directories openfoam-org/12 \
      --testing-singularity-module singularity/4.3.5-other
USAGE
}

# Parse only the explicitly supported options. Unknown arguments are rejected so
# misspelled modes cannot silently trigger a full build.
while [[ $# -gt 0 ]]; do
    case "$1" in
        --image-ref-file)
           if [[ $# -lt 2 || -z $2 || $2 == -* || -n $sourceImageRefFile ]]; then
              echo 'ERROR: Specify --image-ref-file PATH once.' >&2
              exit 1
           fi
           sourceImageRefFile=$2
           shift 2
           ;;
        --workflow)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --workflow requires full, container-only, or singularity-only." >&2
                exit 1
            }
            [[ "$workflowSpecified" == false ]] || {
                echo "ERROR: --workflow may be specified only once." >&2
                exit 1
            }
            workflow="$2"
            workflowSpecified=true
            shift 2
            ;;
        --tests-only)
            [[ "$testsOnly" == false ]] || {
                echo "ERROR: --tests-only may be specified only once." >&2
                exit 1
            }
            testsOnly=true
            shift
            ;;
        --include-additional-builds)
            if [[ $includeAdditionalBuilds == true ]]; then
                echo 'ERROR: --include-additional-builds may be specified only once.' >&2
                exit 1
            fi
            includeAdditionalBuilds=true
            shift
            ;;
        --build-entry|--build-arg)
            if [[ $# -lt 2 || -z $2 || $2 == -* ]]; then
                printf 'ERROR: %s requires a value.\n' "$1" >&2
                exit 1
            fi
            if [[ $1 == --build-entry ]]; then
                commandLineEntries+=("$2")
            else
                commandLineBuildArguments+=("$2")
            fi
            shift 2
            ;;
        --only-directories)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --only-directories requires a comma-separated list." >&2
                exit 1
            }
            [[ -z "$onlyDirectoriesInput" ]] || {
                echo "ERROR: --only-directories may be specified only once." >&2
                exit 1
            }
            onlyDirectoriesInput="$2"
            shift 2
            ;;
        --building-singularity-module)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --building-singularity-module requires <module>." >&2
                exit 1
            }
            buildingSingularityModule="$2"
            buildingSingularityModuleSpecified=true
            shift 2
            ;;
        --testing-singularity-module)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --testing-singularity-module requires <module>." >&2
                exit 1
            }
            testingSingularityModule="$2"
            shift 2
            ;;
        --testing-partition)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --testing-partition requires <name>." >&2
                exit 1
            }
            testingPartition="$2"
            shift 2
            ;;
        --testing-reservation)
            [[ $# -ge 2 && -n "$2" ]] || {
                echo "ERROR: --testing-reservation requires <name>." >&2
                exit 1
            }
            testingReservation="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# A build-only setting would otherwise be silently ignored in tests-only mode.
case "$workflow" in
    full|container-only|singularity-only)
        ;;
    *)
        echo "ERROR: Unsupported workflow '$workflow'." >&2
        echo "Valid workflows: full, container-only, singularity-only" >&2
        exit 1
        ;;
esac

# Derive the effective stages from the image scope first, then let --tests-only
# disable every build stage without changing which image types are tested.
buildContainer=false
buildSingularity=false
testContainer=false
testSingularity=false
submitFunctionalTests=false
case "$workflow" in
    full)
        buildContainer=true; buildSingularity=true
        testContainer=true; testSingularity=true; submitFunctionalTests=true
        ;;
    container-only)
        buildContainer=true; testContainer=true
        ;;
    singularity-only)
        buildSingularity=true; testSingularity=true; submitFunctionalTests=true
        ;;
esac
if [[ "$testsOnly" == true ]]; then
    buildContainer=false
    buildSingularity=false
fi

# Podman is required when the effective matrix builds a Podman image, builds a SIF
# from the existing local Podman image, or validates/tests a Podman image. The sole
# Podman-independent combination is --tests-only --workflow singularity-only.
requiresPodman=false
if [[ "$buildContainer" == true ||
      "$buildSingularity" == true ||
      "$testContainer" == true ]]; then
    requiresPodman=true
fi

# Reject a build-module override whenever the effective stage matrix does not
# create a SIF; otherwise the option would be accepted but silently ignored.
if [[ "$buildingSingularityModuleSpecified" == true && "$buildSingularity" != true ]]; then
    echo "ERROR: --building-singularity-module requires an active SIF build stage." >&2
    exit 1
fi

# =============================================================================
# User configuration: build parameters and recipe selection
# =============================================================================
# The image builders use Podman as their source container engine on this node.
engineToUse="podman"

# Setonix compile-tool and tutorial jobs are submitted asynchronously to this
# partition by the two test launchers.

# Optional shared NAME=VALUE overrides. Every selected recipe must permit its
# effective overrides. Keep recipe-specific settings in the individual rows.
buildArguments=(
    # "BASE_IMAGE_MPICH_VERSION=3.4.3"
    # "WM_LABEL_SIZE=64"
    # "TP_COMPILE_TASKS=8"
)

# Default build matrix: one normal configuration per recipe. These entries
# are the only ones selected unless optional builds are explicitly requested.
buildMatrix=(
    "openfoam/v2606"
    "openfoam/v2412"
    "openfoam/v2406"
    "openfoam/v2212"
    "openfoam/v2206"
    "openfoam/v2012"
    "openfoam-org/14"
    "openfoam-org/12"
    "openfoam-org/10"
)

# Optional build configurations. Keep them permanently defined but inactive
# during normal runs. --include-additional-builds appends these rows in order.
additionalBuildMatrix=(
    "openfoam/v2606|OF_DEVELOPMENT_BRANCH_TAG=|OF_DEVELOPMENT_COMMIT="
    "openfoam/v2606|WM_LABEL_SIZE=64"
    "openfoam/v2606|OF_DEVELOPMENT_COMMIT="
)

# Validate a path component before it can enter any repository path join.
validRecipeDirectory() {
    [[ $1 =~ ^(openfoam|openfoam-org)/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# Filter selectedEntries by its first field. Check every
# requested directory was found; do not deduplicate or reorder configured rows.
applyOnlyDirectoriesFilter() {
    local input=$1 rawDirectory directory row
    local -a requested=()
    local -A requestedSet=() matched=()
    if [[ $input == ,* || $input == *, || $input == *,,* || $input == *$'\n'* ]]; then
        echo 'ERROR: Invalid comma-separated --only-directories list.' >&2
        return 1
    fi
    IFS=',' read -r -a requested <<< "$input"
    for rawDirectory in "${requested[@]}"; do
        directory="${rawDirectory#"${rawDirectory%%[![:space:]]*}"}"
        directory="${directory%"${directory##*[![:space:]]}"}"
        if ! validRecipeDirectory "$directory" || [[ -v 'requestedSet[$directory]' ]]; then
            printf 'ERROR: Invalid or duplicate --only-directories value: %s\n' "$directory" >&2
            return 1
        fi
        requestedSet[$directory]=1
    done
    local -a candidateRows=("${selectedEntries[@]}")
    selectedEntries=()
    for row in "${candidateRows[@]}"; do
        directory=${row%%|*}
        if [[ -n $directory && -v 'requestedSet[$directory]' ]]; then
            selectedEntries+=("$row")
            matched[$directory]=1
        fi
    done
    for directory in "${!requestedSet[@]}"; do
        if [[ ! -v 'matched[$directory]' ]]; then
            printf 'ERROR: No selected matrix row matches %s. Use --build-entry to add it.\n' "$directory" >&2
            return 1
        fi
    done
}

# Select a single source of rows before initializing Podman or starting builds.
selectedEntries=("${buildMatrix[@]}")
selectionSource='configured buildMatrix'
if (( ${#commandLineEntries[@]} > 0 )); then
    if [[ -n $onlyDirectoriesInput || $includeAdditionalBuilds == true ]]; then
        echo 'ERROR: --build-entry cannot be combined with --only-directories or --include-additional-builds.' >&2
        exit 1
    fi
    selectedEntries=("${commandLineEntries[@]}")
    selectionSource='--build-entry'
else
    if [[ $includeAdditionalBuilds == true ]]; then
        selectedEntries+=("${additionalBuildMatrix[@]}")
        selectionSource='buildMatrix + additionalBuildMatrix'
    fi
    if [[ -n $onlyDirectoriesInput ]]; then
        applyOnlyDirectoriesFilter "$onlyDirectoriesInput" || exit 1
        selectionSource="${selectionSource} filtered by --only-directories"
    fi
fi
if (( ${#selectedEntries[@]} == 0 )); then
    echo 'ERROR: No build entries selected.' >&2
    exit 1
fi

# An explicitly selected source record belongs to one conversion only.
if [[ -n $sourceImageRefFile ]]; then
    if [[ $workflow != singularity-only || $testsOnly == true || ${#selectedEntries[@]} -ne 1 ]]; then
        echo 'ERROR: --image-ref-file requires singularity-only mode with one build entry and no --tests-only.' >&2
        exit 1
    fi
    if [[ ! -f $sourceImageRefFile || ! -r $sourceImageRefFile ]]; then
        printf 'ERROR: Cannot read image reference file: %s\n' "$sourceImageRefFile" >&2
        exit 1
    fi
fi

# =============================================================================
# Repository layout and shared tool paths
# =============================================================================
# REPOSITORY_ROOT can override the standard Pawsey repository location. The
# default derives it from MYSCRATCH, which must therefore be available when no
# explicit override is supplied.
#
# The OpenFOAM application tree separates the upstream image definitions from
# Pawsey's build, validation, and testing layer. Recipe paths used by this
# orchestrator are therefore resolved below pawsey-staff, where each version
# directory links to its authoritative Dockerfile and template files.
repositoryRoot="${REPOSITORY_ROOT:-${MYSCRATCH}/pawsey-containers}"
openfoamRoot="${repositoryRoot}/setonix/applications/OpenFOAM"
pawseyStaffRoot="${openfoamRoot}/pawsey-staff"
buildingScriptsDir="${pawseyStaffRoot}/buildingScripts"
basicTestsDir="${pawseyStaffRoot}/tests/basic"
setonixTestsDir="${pawseyStaffRoot}/tests/setonix"

# Image creation and Podman-node management tools.
containerBuilder="${buildingScriptsDir}/openfoamContainerBuild.sh"
singularityBuilder="${buildingScriptsDir}/openfoamSingularityBuild.sh"
nodeCleaner="${buildingScriptsDir}/cleanPodmanNode.sh"
nodeChecker="${buildingScriptsDir}/checkPodmanNode.sh"

# Local validation tools and asynchronous Setonix launchers.
imageValidation="${basicTestsDir}/openfoamImageValidation.sh"
basicTests="${basicTestsDir}/openfoamBasicTests.sh"
compileLauncher="${setonixTestsDir}/openfoamCompileToolTestLauncher.sh"
tutorialLauncher="${setonixTestsDir}/openfoamTutorialTestLauncher.sh"

# Validate the complete directory layout before changing Podman state or starting
# any image operation.
requiredDirectories=(
    "$repositoryRoot"
    "$openfoamRoot"
    "$pawseyStaffRoot"
    "$buildingScriptsDir"
    "$basicTestsDir"
    "$setonixTestsDir"
)

for directory in "${requiredDirectories[@]}"; do
    [[ -d "$directory" ]] || {
        echo "ERROR: Missing directory: $directory" >&2
        exit 1
    }
done

# Require only the scripts reached by the effective stage matrix. Podman cleanup
# and readiness tools are not prerequisites for existing-SIF-only testing.
requiredScripts=()
if [[ "$requiresPodman" == true ]]; then
    requiredScripts+=("$nodeCleaner" "$nodeChecker")
fi
[[ "$buildContainer" == true ]] && requiredScripts+=("$containerBuilder")
[[ "$buildSingularity" == true ]] && requiredScripts+=("$singularityBuilder")
if [[ "$testContainer" == true || "$testSingularity" == true ]]; then
    requiredScripts+=("$imageValidation" "$basicTests")
fi
if [[ "$submitFunctionalTests" == true ]]; then
    requiredScripts+=("$compileLauncher" "$tutorialLauncher")
fi

for script in "${requiredScripts[@]}"; do
    [[ -x "$script" ]] || {
        echo "ERROR: Script is not executable: $script" >&2
        exit 1
    }
done

# Initialize Podman only when the effective stage matrix uses it. Existing-SIF-only
# testing can therefore run on a normal work node without /container/setup_podman.sh.
if [[ "$requiresPodman" == true ]]; then
    if ! source /container/setup_podman.sh; then
        echo "ERROR: Failed to source /container/setup_podman.sh." >&2
        exit 1
    fi
    command -v podman >/dev/null 2>&1 || {
        echo "ERROR: podman is unavailable after sourcing /container/setup_podman.sh." >&2
        exit 1
    }
fi

# Validate NAME=VALUE syntax without reinterpreting values as shell commands.
validBuildArgument() {
    [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*= && $1 != *$'\n'* && $1 != *$'\r'* ]]
}

# Resolve one row in the agreed order. Preserve explicit NAME= and stable
# argument order; emit one --build-arg pair per name into buildArgumentOptions.
prepareBuildEntry() {
    local row=$1 argument name
    local -a fields=() names=()
    local -A rowNames=() assignments=()
    if [[ -z $row || $row == *'|' || $row == *'||'* || $row == *$'\n'* || $row == *$'\r'* ]]; then
        echo 'ERROR: Build entry has an empty field or a line break.' >&2
        return 1
    fi
    IFS='|' read -r -a fields <<< "$row"
    recipeDirectory=${fields[0]}
    if ! validRecipeDirectory "$recipeDirectory"; then
        printf 'ERROR: Invalid recipe directory: %s\n' "$recipeDirectory" >&2
        return 1
    fi
    for argument in "${fields[@]:1}"; do
        if ! validBuildArgument "$argument"; then
            printf 'ERROR: Expected a row override in NAME=VALUE form: %s\n' "$argument" >&2
            return 1
        fi
        name=${argument%%=*}
        if [[ -v 'rowNames[$name]' ]]; then
            printf 'ERROR: Duplicate build argument in row: %s\n' "$name" >&2
            return 1
        fi
        rowNames[$name]=1
    done
    for argument in "${buildArguments[@]}" "${commandLineBuildArguments[@]}" "${fields[@]:1}"; do
        if ! validBuildArgument "$argument"; then
            printf 'ERROR: Expected a shared override in NAME=VALUE form: %s\n' "$argument" >&2
            return 1
        fi
        name=${argument%%=*}
        if [[ ! -v 'assignments[$name]' ]]; then
            names+=("$name")
        fi
        assignments[$name]=$argument
    done
    buildArgumentOptions=()
    for name in "${names[@]}"; do
        buildArgumentOptions+=(--build-arg "${assignments[$name]}")
    done

    # Existing-image paths cannot safely identify variants from these overrides:
    # tests-only uses legacy naming/latest, and an explicit record fixes the source.
    if (( ${#buildArgumentOptions[@]} > 0 )) && [[ $testsOnly == true || -n $sourceImageRefFile ]]; then
        echo 'ERROR: Build overrides require a build or recipe-based conversion, not --tests-only or --image-ref-file.' >&2
        return 1
    fi
}

# Display both control axes and the effective stage matrix before processing.
echo "============================================================"
echo "Workflow scope: $workflow"
echo "Tests-only modifier: $([[ "$testsOnly" == true ]] && echo "yes" || echo "no")"
echo "Podman required: $requiresPodman"
echo "Build Podman image: $buildContainer"
echo "Build Singularity SIF: $buildSingularity"
echo "Test Podman image: $testContainer"
echo "Test Singularity SIF: $testSingularity"
echo "Submit compile/tutorial tests: $submitFunctionalTests"
echo "Building Singularity module: $([[ "$buildSingularity" == true ]] && echo "$buildingSingularityModule" || echo "not used")"
echo "Testing Singularity module: $([[ "$testSingularity" == true ]] && echo "$testingSingularityModule" || echo "not used")"
echo "Testing partition: $([[ "$submitFunctionalTests" == true ]] && echo "$testingPartition" || echo "not used")"
echo "Testing reservation: $([[ "$submitFunctionalTests" == true ]] && echo "${testingReservation:-none}" || echo "not used")"
# Show the complete ordered execution plan before attempting any build. Use the
# same argument-merging function as the execution loop so the displayed overrides
# reflect recipe defaults, shared overrides, CLI overrides and entry overrides.
# Invalid rows are reported here but remain isolated failures in the main loop.
printf 'Build selection: %s\n' "$selectionSource"
printf 'Planned build entries: %d\n' "${#selectedEntries[@]}"
for planIndex in "${!selectedEntries[@]}"; do
    planEntry=${selectedEntries[$planIndex]}
    printf '\n  [%d/%d] %s\n' \
        "$((planIndex + 1))" "${#selectedEntries[@]}" "$planEntry"
    if prepareBuildEntry "$planEntry"; then
        printf '    Recipe: %s\n' "$recipeDirectory"
        if (( ${#buildArgumentOptions[@]} == 0 )); then
            echo '    Build arguments: recipe defaults (no overrides)'
        else
            echo '    Effective build-argument overrides:'
            for ((planArgIndex = 0; planArgIndex < ${#buildArgumentOptions[@]}; planArgIndex += 2)); do
                printf '      %s\n' "${buildArgumentOptions[planArgIndex + 1]}"
            done
        fi
    else
        echo '    INVALID: this entry will be reported as failed; later entries will still run.'
    fi
done
printf '\n'
echo "============================================================"

# =============================================================================
# Per-entry status tracking
# =============================================================================
# Successful and failed build entries are retained separately for the final summary.
successfulRecipes=()
failedRecipes=()
declare -A failedStages=()
declare -A recipeResultDetails=()

# Record one failed stage and its exit status without terminating the full job.
# The caller remains responsible for continuing immediately to the next recipe.
recordFailure() {
    local recipeDirectory="$1"
    local failedStage="$2"
    local exitStatus="$3"

    failedRecipes+=("$recipeDirectory")
    failedStages["$recipeDirectory"]="${failedStage} (exit status ${exitStatus})"

    echo "ERROR: $recipeDirectory failed during $failedStage (exit status $exitStatus)." >&2
    echo "ERROR: Later stages for this recipe are skipped." >&2
}

# =============================================================================
# Podman-node cleanup and readiness validation
# =============================================================================
# Return the node to a consistent state before every selected recipe. The
# dedicated cleaner handles services, processes, and mounts. The explicit Podman
# operations below remove persisted objects that are outside that cleaner's
# intentionally limited scope.
prepareNode() {
    local output=""
    local -a ids=()

    # Remove transient build services, matching user processes, and stale FUSE
    # overlay mounts according to the dedicated cleaner's production policy.
    "$nodeCleaner" --clean || return $?

    # Remove exited ordinary containers and their associated anonymous volumes.
    output=$(podman ps -aq --filter status=exited) || return $?
    if [[ -n "$output" ]]; then
        mapfile -t ids <<< "$output"
        podman rm --volumes "${ids[@]}" || return $?
    else
        echo "No exited ordinary containers found."
    fi

    # Remove all external Buildah storage container records. These can remain
    # after interrupted or failed image builds and interfere with later work.
    output=$(podman ps -aq --external --no-trunc) || return $?
    if [[ -n "$output" ]]; then
        mapfile -t ids <<< "$output"
        podman rm --storage --force "${ids[@]}" || return $?
    else
        echo "No external Buildah storage containers found."
    fi

    # Querying a large Podman image store can be quiet for several minutes. Print
    # an explicit progress notice so the expected delay is not mistaken for a hang.
    echo "Checking for dangling Podman images."
    echo "This storage scan may take a couple of minutes; no output is expected while it runs."
    output=$(podman images -q --filter dangling=true) || return $?
    if [[ -n "$output" ]]; then
        mapfile -t ids <<< "$output"
        podman rmi "${ids[@]}" || return $?
    else
        echo "No dangling images found."
    fi

    # Perform the final readiness check only after cleanup has completed.
    "$nodeChecker"
}

# =============================================================================
# Existing image resolution
# =============================================================================
# Resolve exactly one SIF through the latest successful Singularity conversion
# artifact. The canonical path is used by all Singularity tests and launchers.
resolveSingularityImage() {
    local recipePath="$1"
    local latestDir="${recipePath}/artifacts/singularity/latest"
    local -a candidates=()

    [[ -d "$latestDir" ]] || {
        echo "ERROR: Missing latest Singularity artifact directory: $latestDir" >&2
        return 1
    }

    mapfile -t candidates < <(
        find -L "$latestDir" -maxdepth 1 -type f -name '*.sif' -print
    )

    (( ${#candidates[@]} == 1 )) || {
        echo "ERROR: Expected exactly one SIF in $latestDir; found ${#candidates[@]}." >&2
        return 1
    }

    singularityImage=$(realpath "${candidates[0]}")
    [[ -f "$singularityImage" ]] || {
        echo "ERROR: Resolved Singularity image does not exist: $singularityImage" >&2
        return 1
    }

    echo "Singularity image: $singularityImage"
}

# Derive the exact expected Podman image reference from the selected recipe's
# Dockerfile ARG defaults and any configured buildArguments overrides, then
# verify that this exact image exists in local Podman storage. Checking the
# complete repository:tag avoids false ambiguity errors when older builds of the
# same OpenFOAM version (for example with a different MPICH version or label
# size) are also present in Podman storage.
resolvePodmanImageReference() {
    local recipePath="$1"
    local configFile="${recipePath}/buildAndValidationConfig/openfoamBuildAndValidation.config"
    local recipeFile=""
    local OF_FORK=""
    local OF_VERSION=""
    local GCC_VERSION=""
    local WM_LABEL_SIZE=""
    local WM_PRECISION_OPTION=""
    local WM_COMPILE_OPTION=""
    local OS_VERSION=""
    local MPICH_VERSION=""
    local argument=""
    local argName=""
    local argValue=""
    local -A buildArgValues=()
    local expectedImage=""
    local localImageReference=""

    if [[ ! -r "$configFile" ]]; then
        echo "ERROR: Build-validation configuration is not readable: $configFile" >&2
        return 1
    fi

    # Load OPENFOAM_FORK and OPENFOAM_VERSION in a subshell or local scope to locate the recipe.
    eval "$(
        unset OPENFOAM_FORK OPENFOAM_VERSION
        # shellcheck source=/dev/null
        source "$configFile"
        printf 'local OPENFOAM_FORK=%q\n' "${OPENFOAM_FORK:-}"
        printf 'local OPENFOAM_VERSION=%q\n' "${OPENFOAM_VERSION:-}"
    )"

    if [[ -z "$OPENFOAM_FORK" || -z "$OPENFOAM_VERSION" ]]; then
        echo "ERROR: OPENFOAM_FORK and OPENFOAM_VERSION must be defined in $configFile" >&2
        return 1
    fi

    recipeFile="${recipePath}/${OPENFOAM_FORK}--${OPENFOAM_VERSION}.dockerfile"
    if [[ ! -f "$recipeFile" ]]; then
        echo "ERROR: OpenFOAM docker recipe not found: $recipeFile" >&2
        return 1
    fi

    for argument in "${buildArguments[@]}"; do
        if [[ "$argument" == *=* ]]; then
            argName="${argument%%=*}"
            argValue="${argument#*=}"
            buildArgValues["$argName"]="$argValue"
        fi
    done

    OF_FORK=$(grep '^ARG OF_FORK=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    OF_VERSION=$(grep '^ARG OF_VERSION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    GCC_VERSION=$(grep '^ARG GCC_VERSION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    WM_LABEL_SIZE=$(grep '^ARG WM_LABEL_SIZE=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    WM_PRECISION_OPTION=$(grep '^ARG WM_PRECISION_OPTION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    WM_COMPILE_OPTION=$(grep '^ARG WM_COMPILE_OPTION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    OS_VERSION=$(grep '^ARG BASE_IMAGE_OS_VERSION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)
    MPICH_VERSION=$(grep '^ARG BASE_IMAGE_MPICH_VERSION=' "$recipeFile" 2>/dev/null | cut -d'"' -f2)

    # Apply configured buildArguments overrides using the same precedence as the builders.
    OF_FORK="${buildArgValues[OF_FORK]:-$OF_FORK}"
    OF_VERSION="${buildArgValues[OF_VERSION]:-$OF_VERSION}"
    GCC_VERSION="${buildArgValues[GCC_VERSION]:-$GCC_VERSION}"
    WM_LABEL_SIZE="${buildArgValues[WM_LABEL_SIZE]:-$WM_LABEL_SIZE}"
    WM_PRECISION_OPTION="${buildArgValues[WM_PRECISION_OPTION]:-$WM_PRECISION_OPTION}"
    WM_COMPILE_OPTION="${buildArgValues[WM_COMPILE_OPTION]:-$WM_COMPILE_OPTION}"
    OS_VERSION="${buildArgValues[BASE_IMAGE_OS_VERSION]:-$OS_VERSION}"
    MPICH_VERSION="${buildArgValues[BASE_IMAGE_MPICH_VERSION]:-$MPICH_VERSION}"

    if [[ -z "$OF_FORK" || -z "$OF_VERSION" || -z "$GCC_VERSION" || \
          -z "$WM_LABEL_SIZE" || -z "$WM_PRECISION_OPTION" || -z "$WM_COMPILE_OPTION" || \
          -z "$OS_VERSION" || -z "$MPICH_VERSION" ]]; then
        echo "ERROR: Failed to extract required image-tag variables from $recipeFile" >&2
        return 1
    fi

    expectedImage="${OF_FORK}:${OF_VERSION}-gcc${GCC_VERSION}${WM_PRECISION_OPTION}Int${WM_LABEL_SIZE}${WM_COMPILE_OPTION}-mpich${MPICH_VERSION}-ubuntu${OS_VERSION}"
    localImageReference="localhost/${expectedImage}"

    if ! podman images -q "$localImageReference" | grep -q .; then
        echo "ERROR: Expected Podman image does not exist in local storage: $localImageReference" >&2
        return 1
    fi

    # Podman lists locally tagged images with a localhost/ prefix, but the
    # validation scripts compare the supplied reference with the configured
    # OpenFOAM repository name (for example openfoam:v2606-...). Podman
    # resolves that unqualified reference back to localhost automatically.
    podmanImage="$expectedImage"
    echo "Podman test reference: $podmanImage"
}

# =============================================================================
# Main workflow: build and test according to the selected stage matrix
# =============================================================================
testingLauncherArgs=(
    --partition "$testingPartition"
    --singularity-module "$testingSingularityModule"
    --submit-only
)
if [[ -n "$testingReservation" ]]; then
    testingLauncherArgs+=(--reservation "$testingReservation")
fi

# Resolve each logical recipe selection below the Pawsey-specific tree. The
# version directory supplies the build and validation configuration and links
# to the authoritative image-definition files in the top-level fork tree.
for entryIndex in "${!selectedEntries[@]}"; do
    entry=${selectedEntries[$entryIndex]}
    entryLabel="entry $((entryIndex + 1)): $entry"
    if ! prepareBuildEntry "$entry"; then
        recordFailure "$entryLabel" "build-entry validation" 1
        continue
    fi
    recipePath="${pawseyStaffRoot}/${recipeDirectory}"
    podmanImage=""
    imageRefFile="$sourceImageRefFile"
    singularityImage=""
    recipeStageResults=()

    echo
    echo "================================================================"
    echo "Processing OpenFOAM build $entryLabel"
    echo "Recipe path: $recipePath"
    echo "Workflow scope: $workflow"
    echo "Tests-only modifier: $testsOnly"
    echo "================================================================"

    if [[ ! -d "$recipePath" ]]; then
        recordFailure "$entryLabel" "recipe-directory validation" 1
        continue
    fi

    echo
    echo "$(basename "$0"): -----------------------------------------"
    echo "Podman build-node preparation"
    if [[ "$requiresPodman" == true ]]; then
        echo "Podman is required by the effective stage matrix."
        if ! prepareNode; then
            status=1
            recordFailure "$entryLabel" "Podman-node preparation" "$status"
            continue
        fi
    else
        echo "SKIP: Podman is not required by the effective stage matrix."
    fi

    echo
    echo "$(basename "$0"): -----------------------------------------"
    echo "Build-stage selection and execution"

    if [[ "$buildContainer" == true ]]; then
        # Keep a private per-build record. Never use a shared latest pointer or
        # reconstruct a tag that can contain a unique fallback suffix.
        if ! handoffRoot=$(mkdir -p -- "$recipePath/artifacts/container-handoffs" &&
            mktemp -d -- "$recipePath/artifacts/container-handoffs/run.XXXXXXXX"); then
            recordFailure "$entryLabel" "image reference directory" 1; continue
        fi
        imageRefFile="$handoffRoot/image-ref.txt"
        if ! "$containerBuilder" --engine "$engineToUse" --recipe-dir "$recipePath" \
            --image-ref-file "$imageRefFile" "${buildArgumentOptions[@]}"; then
            recordFailure "$entryLabel" "Podman image build" 1; continue
        fi
        imageRefLines=()
        if [[ ! -f $imageRefFile || ! -r $imageRefFile ]] ||
            ! mapfile -t imageRefLines < "$imageRefFile" ||
            [[ ${#imageRefLines[@]} -ne 6 || ! ${imageRefLines[0]:-} =~ ^[a-z0-9][a-z0-9._-]*:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
            echo "ERROR: Missing or invalid image reference: $imageRefFile" >&2
            recordFailure "$entryLabel" "Podman image reference handoff" 1; continue
        fi
        podmanImage=${imageRefLines[0]}
        echo "Built image reference: $podmanImage ($imageRefFile)"
        recipeStageResults+=("Podman image build: completed")
    else
        echo "SKIP: Podman image creation ($workflow workflow)."
    fi

    if [[ "$buildSingularity" == true ]]; then
        # Pass either an exact record or recipe overrides, never both. The
        # converter handles the same local-image lookup in either workflow.
        conversionSourceOptions=("${buildArgumentOptions[@]}")
        if [[ -n $imageRefFile ]]; then
            conversionSourceOptions=(--image-ref-file "$imageRefFile")
        fi
        if ! "$singularityBuilder" --engine "$engineToUse" --recipe-dir "$recipePath" \
            --singularity-module "$buildingSingularityModule" "${conversionSourceOptions[@]}"; then
            recordFailure "$entryLabel" "Singularity image build" 1; continue
        fi
        recipeStageResults+=("Singularity SIF build: completed")
    else
        echo "SKIP: Singularity SIF creation ($workflow workflow)."
    fi

    echo
    echo "$(basename "$0"): -----------------------------------------"
    echo "Podman image validation and basic tests"

    if [[ "$testContainer" == true ]]; then
        if [[ -z $podmanImage ]] && ! resolvePodmanImageReference "$recipePath"; then
            status=1; recordFailure "$entryLabel" "Podman image reference resolution" "$status"; continue
        fi
        if ! "$imageValidation" --recipe-dir "$recipePath" --engine "$engineToUse" --image "$podmanImage"; then
            status=1; recordFailure "$entryLabel" "Podman image validation" "$status"; continue
        fi
        recipeStageResults+=("Podman image validation: passed")
        if ! "$basicTests" --recipe-dir "$recipePath" --engine "$engineToUse" --image "$podmanImage"; then
            status=1; recordFailure "$entryLabel" "Podman basic tests" "$status"; continue
        fi
        recipeStageResults+=("Podman basic tests: passed")
    else
        echo "SKIP: Podman validation and basic tests ($workflow workflow)."
    fi

    echo
    echo "$(basename "$0"): -----------------------------------------"
    echo "Singularity image validation and basic tests"

    if [[ "$testSingularity" == true ]]; then
        if ! resolveSingularityImage "$recipePath"; then
            status=1; recordFailure "$entryLabel" "Singularity image resolution" "$status"; continue
        fi
        if ! "$imageValidation" --recipe-dir "$recipePath" --engine singularity             --image "$singularityImage" --singularity-module "$testingSingularityModule"; then
            status=1; recordFailure "$entryLabel" "Singularity image validation" "$status"; continue
        fi
        recipeStageResults+=("Singularity image validation: passed")
        if ! "$basicTests" --recipe-dir "$recipePath" --engine singularity             --image "$singularityImage" --singularity-module "$testingSingularityModule"; then
            status=1; recordFailure "$entryLabel" "Singularity basic tests" "$status"; continue
        fi
        recipeStageResults+=("Singularity basic tests: passed")
    else
        echo "SKIP: Singularity validation and basic tests ($workflow workflow)."
    fi

    echo
    echo "$(basename "$0"): -----------------------------------------"
    echo "Compile-tool and tutorial workflow submission"

    if [[ "$submitFunctionalTests" == true ]]; then
        if ! "$compileLauncher" --recipe-dir "$recipePath" --image "$singularityImage"             "${testingLauncherArgs[@]}"; then
            status=1; recordFailure "$entryLabel" "compile-tool test submission" "$status"; continue
        fi
        recipeStageResults+=("Compile-tool workflow: submitted")
        if ! "$tutorialLauncher" --recipe-dir "$recipePath" --image "$singularityImage"             "${testingLauncherArgs[@]}"; then
            status=1; recordFailure "$entryLabel" "tutorial-test submission" "$status"; continue
        fi
        recipeStageResults+=("Tutorial workflow: submitted")
    else
        echo "SKIP: Compile and tutorial test submissions ($workflow workflow)."
    fi

    successfulRecipes+=("$entryLabel")
    recipeResultDetails["$entryLabel"]=$(printf '%s\n' "${recipeStageResults[@]}")
    if [[ "$submitFunctionalTests" == true ]]; then
        echo "Completed synchronous stages and Setonix submissions: $entryLabel"
    else
        echo "Completed synchronous stages: $entryLabel"
    fi
done

# =============================================================================
# Final summary and process exit status
# =============================================================================
# COMPLETED means every synchronous stage selected for that recipe succeeded.
# A submitted workflow is listed separately and is never presented as a pass.
echo
echo "================================================================"
echo "OpenFOAM multi-image build and test summary"
echo "================================================================"

echo "Build entries completed without synchronous failures: ${#successfulRecipes[@]}"
for recipe in "${successfulRecipes[@]}"; do
    echo "  COMPLETED: $recipe"
    while IFS= read -r stageResult; do
        [[ -n "$stageResult" ]] && echo "    - $stageResult"
    done <<< "${recipeResultDetails[$recipe]}"
done

echo
echo "Build entries with synchronous failures: ${#failedRecipes[@]}"
for recipe in "${failedRecipes[@]}"; do
    echo "  FAILED: $recipe"
    echo "    - ${failedStages[$recipe]}"
    echo "    - Later stages were skipped"
done

# Return a nonzero overall status when any selected recipe failed, while retaining
# the complete per-recipe summary above.
if (( ${#failedRecipes[@]} > 0 )); then
    echo
    echo "RESULT: One or more build entries had a synchronous build, validation, test, or submission failure." >&2
    exit 1
fi

if [[ "$submitFunctionalTests" == true ]]; then
    echo
    echo "RESULT: All selected synchronous stages completed successfully."
    echo "The compile-tool and tutorial workflows were submitted successfully, but their"
    echo "final Slurm results were not collected by this job and must be reviewed later."
else
    echo
    echo "RESULT: All selected synchronous build and local-test stages completed successfully."
fi
