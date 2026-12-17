
FROM hashicorp/terraform

WORKDIR /home/buildpiper

# Install common dependencies and AWS CLI
RUN apk --no-cache add \
    bash \
    aws-cli \
    jq \
    gettext \
    libintl \
    curl \
    python3 \
    py3-pip \
    py3-virtualenv \
    docker-cli \
    ca-certificates \
    tar \
    gzip \
    openssl \
    && addgroup -g 65522 buildpiper \
    && adduser -D -h /home/buildpiper -u 65522 -G buildpiper buildpiper \
    && mkdir -p /home/buildpiper \
    && chown -R buildpiper:buildpiper /home/buildpiper

# Install Google Cloud CLI
RUN ARCH="$(uname -m)" && \
    case "$ARCH" in \
      x86_64) GCLOUD_ARCH="x86_64" ;; \
      aarch64) GCLOUD_ARCH="arm" ;; \
      *) echo "Unsupported architecture: $ARCH" && exit 1 ;; \
    esac && \
    curl -fsSL \
      "https://dl.google.com/dl/cloudsdk/channels/rapid/downloads/google-cloud-cli-linux-${GCLOUD_ARCH}.tar.gz" \
      -o /tmp/google-cloud-cli.tar.gz && \
    mkdir -p /opt && \
    tar -xzf /tmp/google-cloud-cli.tar.gz -C /opt && \
    /opt/google-cloud-sdk/install.sh \
      --quiet \
      --usage-reporting=false \
      --command-completion=false \
      --path-update=false && \
    rm -f /tmp/google-cloud-cli.tar.gz

# Add Google Cloud CLI to PATH
ENV PATH="/opt/google-cloud-sdk/bin:${PATH}"

# Terraform and cloud CLI configuration
ENV SLEEP_DURATION=5s
ENV INSTRUCTION="plan"

# Disable interactive prompts
ENV CLOUDSDK_CORE_DISABLE_PROMPTS=1

COPY build.sh .

ADD BP-BASE-SHELL-STEPS /opt/buildpiper/shell-functions/

ENTRYPOINT ["./build.sh"]
