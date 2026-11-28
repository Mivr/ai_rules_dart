# The container the Apple pin step runs in when Docker is there (`bazel run //:apple_pin`).
# The official Ruby image by digest, CocoaPods and every gem under it by Gemfile.lock (with checksums).
# git and curl are what CocoaPods' downloader shells out to, rsync is what it copies local pods with,
# unzip, xz-utils and bzip2 unpack archives; build-essential compiles the gems' C parts. The Debian
# packages are those of the image's release, not pinned one by one.
FROM ruby@sha256:b5a2eaadcdde89e3ccbe9113ba23c9e890a6381f4e928bc76e3c91423a325452
RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl ca-certificates build-essential unzip xz-utils bzip2 rsync file \
 && rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock /pin-gems/
RUN BUNDLE_GEMFILE=/pin-gems/Gemfile BUNDLE_FROZEN=true bundle install \
 && gem list --local > /gems.txt
# The cache of CocoaPods and the pin, a volume or a host directory; any user may write into it.
RUN mkdir -m 1777 /apple_pin_cache
# Every Ruby process in the container (`ruby pin.rb`, and the `pod` it loads) runs the locked gems and no other.
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8 COCOAPODS_DISABLE_STATS=true \
    BUNDLE_GEMFILE=/pin-gems/Gemfile BUNDLE_FROZEN=true RUBYOPT=-rbundler/setup
