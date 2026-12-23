# Disposable privileged runtime image for scripts/replication/network_partition_drill.sh.
# Digest-pinned official PG18.7 image plus kernel networking tools (iproute2,
# iptables-nft, nftables) and procps for process-tree cleanup/inspection.
# Build only for the gated experimental real-netns network-partition drill.
FROM postgres@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      iproute2 iptables nftables procps \
 && rm -rf /var/lib/apt/lists/* \
 && ip -V \
 && tc -V \
 && iptables --version \
 && nft --version \
 && ps --version
