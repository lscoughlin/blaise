# QEMU for scripts/freebsd-vm.sh with BLAISE_FREEBSD_BACKEND=docker:
#   docker build -t blaise-qemu scripts/docker-guests/freebsd
FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends qemu-system-x86 qemu-utils netcat-openbsd \
 && rm -rf /var/lib/apt/lists/*
