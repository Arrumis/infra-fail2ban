FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    fail2ban \
    curl \
    jq \
    ca-certificates \
    tzdata \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

ENV TZ=Asia/Tokyo

RUN rm -f /etc/fail2ban/jail.d/sshd.conf
RUN rm -f /etc/fail2ban/jail.d/defaults-debian.conf

RUN mkdir -p /etc/fail2ban

COPY scripts/cloudflare-list.sh /usr/local/bin/cloudflare-list
RUN chmod 0755 /usr/local/bin/cloudflare-list

VOLUME ["/data"]

CMD ["fail2ban-server", "-f", "-x"]
