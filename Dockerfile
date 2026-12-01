FROM docker.io/library/amazonlinux:2023 AS base

RUN dnf makecache && dnf upgrade -y \
    && dnf install -y \
        # Bộ LLVM/Clang gốc của AL2023 (khớp đồng bộ version 15.x)
        clang \
        clang-tools-extra \
        llvm \
        lld \
        lldb \
        compiler-rt \
        # Headers C/C++ hệ thống để Clang biên dịch & link chuẩn
        glibc-devel \
        libstdc++-devel \
        # Build system & VCS
        cmake \
        make \
        ninja-build \
        git \
        # Kiểm thử, benchmark & đối chiếu theo kế hoạch dự án
        python3 \
        python3-pip \
        redis6 \
        sqlite \
        sqlite-devel \
        # Profiling & tiện ích tối thiểu trong container
        perf \
        perl \
        procps-ng \
        tar \
        gzip \
        which \
        findutils \
    && dnf clean all \
    && pip3 install --no-cache-dir redis

# Tùy chọn: tạo alias cho redis6 nếu script/lệnh gọi tên redis-cli, redis-benchmark
RUN ln -sf /usr/bin/redis6-cli /usr/local/bin/redis-cli \
    && ln -sf /usr/bin/redis6-benchmark /usr/local/bin/redis-benchmark \
    && ln -sf /usr/bin/redis6-server /usr/local/bin/redis-server

# Mặc định dùng Clang cho CMake / Ninja
ENV CC=/usr/bin/clang \
    CXX=/usr/bin/clang++


FROM base AS dev

ARG USERNAME=vscode
ARG USER_UID=1000
ARG USER_GID=${USER_UID}

RUN dnf install -y shadow-utils sudo \
    && dnf clean all \
    && groupadd --gid ${USER_GID} ${USERNAME} \
    && useradd --uid ${USER_UID} --gid ${USER_GID} -m -s /bin/bash ${USERNAME} \
    && echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${USERNAME} \
    && chmod 0440 /etc/sudoers.d/${USERNAME}

USER ${USERNAME}
WORKDIR /workspace