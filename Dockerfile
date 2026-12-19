FROM ghcr.io/mhsanaei/3x-ui:latest

RUN apk add --no-cache nginx curl jq openssl \
 && mkdir -p /run/nginx /var/www/html /etc/nginx/http.d \
 && rm -f /etc/nginx/http.d/default.conf

COPY entrypoint.sh /entrypoint.sh
COPY decoy.html /var/www/html/index.html
RUN chmod +x /entrypoint.sh

ENV PORT=8080
EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]
