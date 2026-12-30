# Throwaway client + server for tests/run.sh: "me" runs ssh-setup against the
# "srv" and "srv2" accounts on the container's own sshd.
ARG BASE=debian:stable-slim
FROM ${BASE}
RUN apt-get update -qq \
    && apt-get install -y -qq openssh-server openssh-client gawk procps tcsh fish >/dev/null
# sshd refuses key logins to locked accounts, so each one needs some password.
RUN for u in me srv srv2 git; do \
        useradd -m -s /bin/bash "$u" && echo "$u:unused-$(head -c 12 /dev/urandom | base64)" | chpasswd; \
    done; mkdir -p /run/sshd; ssh-keygen -A
