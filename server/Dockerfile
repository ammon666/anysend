# ==============================================================================
# Anysend Hub 多阶段构建 Dockerfile（超小运行镜像）
# ==============================================================================

FROM rust:1-bookworm AS builder
WORKDIR /app

# 先拷贝清单以充分利用 Docker 层缓存
COPY Cargo.toml Cargo.lock* ./
RUN mkdir src && echo "fn main() {}" > src/main.rs \
    && cargo build --release \
    && rm -rf src

# 拷贝真实源码并重新编译
COPY src ./src
RUN touch src/main.rs && cargo build --release

# 运行阶段：仅包含编译产物与 CA 证书
FROM debian:bookworm-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /app/target/release/anysend-hub /usr/local/bin/anysend-hub

ENV BIND_ADDR=0.0.0.0:8080 \
    DATA_DIR=/data \
    RUST_LOG=info

VOLUME ["/data"]
EXPOSE 8080

ENTRYPOINT ["/usr/local/bin/anysend-hub"]
