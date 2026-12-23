FROM alpine:3.19

RUN apk add --no-cache \
    curl \
    bash \
    ca-certificates \
    socat \
    tzdata \
    sqlite \
    nginx \
    gettext \
    jq \
    && ln -sf /usr/share/zoneinfo/Asia/Tehran /etc/localtime

# دانلود و نصب 3x-ui
RUN curl -fsSL https://github.com/mhsanaei/3x-ui/releases/download/v2.8.10/x-ui-linux-amd64.tar.gz -o /tmp/x-ui.tar.gz \
    && tar -xzf /tmp/x-ui.tar.gz -C /usr/local/ \
    && rm /tmp/x-ui.tar.gz \
    && chmod +x /usr/local/x-ui/x-ui

# دانلود و نصب cloudflared
RUN curl -fsSL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 -o /usr/local/bin/cloudflared \
    && chmod +x /usr/local/bin/cloudflared

RUN mkdir -p /etc/x-ui /var/log/x-ui /etc/cloudflared

COPY nginx.conf.template /etc/nginx/nginx.conf.template
COPY setup-cf-tunnel.sh /usr/local/bin/setup-cf-tunnel.sh
COPY start.sh /start.sh
RUN chmod +x /start.sh /usr/local/bin/setup-cf-tunnel.sh

CMD ["/start.sh"]
