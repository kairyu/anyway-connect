# Sourced, not run: the one definition of how the DNS forwarder (anyway-dnsroute) is
# compiled. build-app.sh builds the bundled copy with it, and test/test-support-files.sh
# builds its fixtures with it, so the test always compiles with build-app.sh's flags and
# source list.
#
# Runs as root, so it links only system frameworks: Foundation, Security (for
# PrivilegedProtocol.swift's validation, as the other targets) and SystemConfiguration
# (the dynamic store). Every source under the forwarder's directory is its own; the
# three shared files come from the app's sources.
#
# The output's file name is the module name and so part of the binary: build it as
# anyway-dnsroute, or the code (and the cdhash) differs.
#
# compile_dnsroute <target> <output> <app source dir> <forwarder source dir>
compile_dnsroute() {
    /usr/bin/swiftc -O \
        -target "$1" \
        -framework Foundation -framework Security -framework SystemConfiguration \
        -o "$2" \
        "$3/PrivilegedProtocol.swift" \
        "$3/SplitTunnelRules.swift" \
        "$3/DNSWire.swift" \
        "$4"/*.swift
}
