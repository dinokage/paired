#!/bin/zsh
# Rebuilds paired-relay.dex (the phone-side helpers: PairedRelay.java, the direct Wi-Fi channel, and
# PairedIcon.java, app icons for notifications). Needs a JDK and Android's d8
# (brew install openjdk android-commandlinetools). The built .dex is committed, so building Paired doesn't need these.
set -e
cd "${0:h}"
JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home}
export PATH="$JAVA_HOME/bin:$PATH"
rm -rf out && mkdir out
javac --release 8 -d out PairedRelay.java PairedIcon.java
d8 --min-api 26 --output out out/*.class
cp out/classes.dex paired-relay.dex
rm -rf out
echo "built paired-relay.dex"
