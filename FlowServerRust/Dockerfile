FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata \
    && addgroup -S flowuser \
    && adduser -S -G flowuser -H -D flowuser

ENV TZ=Europe/Paris

WORKDIR /app
COPY flow-server /app/flow-server
COPY etat-des-ascenseurs.csv ./etat-des-ascenseurs.csv
COPY data/ ./data/

RUN mkdir -p /app/cache \
    && chmod +x /app/flow-server \
    && chown -R flowuser:flowuser /app /app/cache

USER flowuser

EXPOSE 3001
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD wget -qO- http://127.0.0.1:3001/api/health >/dev/null || exit 1
CMD ["/app/flow-server"]
