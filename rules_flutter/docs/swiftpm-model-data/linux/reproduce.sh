#!/bin/bash
# Reproduces swiftpm-model-data/linux/ (issue #246): the 20 package checkouts of the macOS data
# measured with the official swift image on Linux, compared after path normalisation.
# Needs docker, git, python3, network. Usage: reproduce.sh [swift-image-tag, default 6.4.2]
# Downloaded sources are untrusted data: each package gets its own directory under $WORK, the scripts
# stay here, and the only code of a package that runs is SwiftPM's manifest evaluation in the container.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tag=${1:-6.4.2}; image=swift:$tag
work=$(mktemp -d); out=$work/out; mkdir -p "$out"
declare -A url=(
 [AppAuth-iOS]=https://github.com/openid/AppAuth-iOS.git
 [GTMAppAuth]=https://github.com/google/GTMAppAuth.git
 [GoogleAppMeasurement]=https://github.com/google/GoogleAppMeasurement.git
 [GoogleDataTransport]=https://github.com/google/GoogleDataTransport.git
 [GoogleSignIn-iOS]=https://github.com/google/GoogleSignIn-iOS.git
 [GoogleUtilities]=https://github.com/google/GoogleUtilities.git
 [abseil-cpp-binary]=https://github.com/google/abseil-cpp-binary.git
 [app-check]=https://github.com/google/app-check.git
 [firebase-ios-sdk]=https://github.com/firebase/firebase-ios-sdk
 [google-ads-on-device-conversion-ios-sdk]=https://github.com/googleads/google-ads-on-device-conversion-ios-sdk
 [grpc-binary]=https://github.com/google/grpc-binary.git
 [gtm-session-fetcher]=https://github.com/google/gtm-session-fetcher.git
 [interop-ios-for-google-sdks]=https://github.com/google/interop-ios-for-google-sdks.git
 [leveldb]=https://github.com/firebase/leveldb.git
 [nanopb]=https://github.com/firebase/nanopb.git
 [promises]=https://github.com/google/promises.git
 [sentry-cocoa]=https://github.com/getsentry/sentry-cocoa
 [stripe-ios-spm]=https://github.com/stripe/stripe-ios-spm)
dirs=$(ls "$here/../packages" | sed 's/\..*//' | sort -u)   # <name>@<rev12> as in the macOS data
mkdir -p "$work/w"
for d in $dirs; do
  git clone -q --no-checkout --filter=blob:none "${url[${d%@*}]}" "$work/w/$d"
  git -C "$work/w/$d" checkout -q "${d#*@}"
done
docker pull -q "$image" >/dev/null
docker run --rm "$image" swift --version >"$out/swift-version.txt" 2>&1
{ echo "image: $image"; echo "cpus: $(nproc)"; echo "docker: $(docker --version)"; echo "kernel: $(uname -sr)"; } >"$out/machine.txt"
for d in $dirs; do   # one fresh container per package: empty home, empty caches
  docker run --rm -v "$work/w:/w" -v "$out:/out" -v "$here/measure_one.sh:/measure_one.sh:ro" \
    "$image" bash /measure_one.sh "$d"
done
mkdir -p "$here/packages"
for d in $dirs; do for k in dump describe deps; do
  [ -s "$out/$d.$k.raw" ] && python3 -I "$here/normalise.py" /w "$out/$d.$k.raw" $k >"$here/packages/$d.$k.json"
done; done
cp "$out/swift-version.txt" "$out/machine.txt" "$here/"
python3 -I - "$out" "$here/timings.tsv" <<'P'
import glob, os, sys
rows = ["package\tcommand\tstate\texit\tseconds"]
for f in sorted(glob.glob(sys.argv[1] + "/*.times")):
    pkg = os.path.basename(f)[:-6]
    for line in open(f):
        l, rc, s = line.split()
        c, st = l.rsplit("_", 1)
        rows.append(f"{pkg}\t{c}\t{st}\t{rc}\t{s}")
open(sys.argv[2], "w").write("\n".join(rows) + "\n")
P
python3 -I "$here/compare.py" "$here/../packages" "$here/packages" >"$here/comparison.tsv"
echo "done: $here/comparison.tsv $here/timings.tsv (scratch: $work)"
