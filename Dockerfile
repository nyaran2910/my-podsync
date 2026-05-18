FROM ghcr.io/mxpv/podsync:latest

RUN apk --no-cache add aws-cli deno nodejs

COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]
