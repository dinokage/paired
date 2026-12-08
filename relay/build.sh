#!/bin/zsh
# Rebuilds paired-relay.dex (the phone-side relay) from PairedRelay.java. Needs a JDK and Android's d8
# (brew install openjdk android-commandlinetools). The built .dex is committed, so building Paired doesn't need these.
set -e
cd "${0:h}"
JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home}
export PATH="$JAVA_HOME/bin:$PATH"
rm -rf out && mkdir out
javac --release 8 -d out PairedRelay.java
d8 --min-api 21 --output out out/PairedRelay*.class
cp out/classes.dex paired-relay.dex
rm -rf out
echo "built paired-relay.dex"
