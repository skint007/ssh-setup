#!/bin/bash
# End-to-end tests for ssh-setup.sh. Needs docker.
#
#   tests/run.sh [base-image...]     default: a spread of OpenSSH versions
#   ONLY="name..." tests/run.sh      run just these scenarios
#   SCRIPT=/path/to/ssh-setup.sh     test another copy of the script
#
# Every scenario in scenarios.sh gets its own container with a real sshd, so
# nothing touches your own ~/.ssh and scenarios can't affect each other.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script=$(readlink -f "${SCRIPT:-$here/../ssh-setup.sh}")
images=("$@")
if (( ${#images[@]} == 0 )); then
    # OpenSSH 7.6, 8.2, 9.2, and whatever is newest
    images=(ubuntu:18.04 ubuntu:20.04 debian:bookworm-slim debian:sid-slim)
fi
read -ra scenarios <<< "${ONLY:-$(sed -n 's/^test_\([a-z0-9_]*\)().*/\1/p' "$here/scenarios.sh" | tr '\n' ' ')}"

jobs=$(nproc); (( jobs > 8 )) && jobs=8
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

tag_for() { printf 'ssh-setup-test:%s' "${1//[^A-Za-z0-9.-]/-}"; }

pids=()
for image in "${images[@]}"; do
    docker build -q --build-arg BASE="$image" -t "$(tag_for "$image")" "$here" >/dev/null &
    pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done

# The timeout runs inside the container, so a hung scenario takes it down too.
for image in "${images[@]}"; do
    for scenario in "${scenarios[@]}"; do
        printf '%s\0%s\0%s\0' "$(tag_for "$image")" "$scenario" "$out/${image//[^A-Za-z0-9.-]/-}.$scenario"
    done
done | xargs -0 -n3 -P"$jobs" bash -c '
    docker run --rm --init -v "$1:/tests:ro" -v "$2:/ssh-setup.sh:ro" "$3" \
        timeout 60 bash /tests/scenarios.sh "$4" > "$5" 2>&1 && touch "$5.ok"
    exit 0' _ "$here" "$script"

failed=0
for image in "${images[@]}"; do
    passed=0
    for scenario in "${scenarios[@]}"; do
        log="$out/${image//[^A-Za-z0-9.-]/-}.$scenario"
        if [[ -e "$log.ok" ]]; then
            passed=$((passed + 1))
        else
            failed=$((failed + 1))
            echo "FAILED $scenario on $image"
            sed 's/^/    /' "$log"
        fi
    done
    echo "$image: $passed of ${#scenarios[@]} scenarios passed"
done
(( failed == 0 ))
