# Disposable privileged-Docker lab image for scripts/ops/filesystem_fault_drill.sh.
# Builds on official postgres:18 (PG18.7 tools) plus dmsetup/e2fsprogs/util-linux
# for loop + device-mapper (linear/error) + ext4 scenarios. Never mount host
# ~/.cargo writable; run the drill with --privileged and a container-local
# --work-dir (/tmp) while mounting pgrust artifacts read-only and evidence
# output as a writable bind/tmpfs.
FROM postgres:18
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      dmsetup e2fsprogs util-linux \
 && rm -rf /var/lib/apt/lists/*
