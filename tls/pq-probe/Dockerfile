# OpenSSL 3.5 (Alpine 3.23) is the first LTS OpenSSL with ML-KEM; busybox httpd serves the metrics file.
FROM alpine:3.23.8
RUN apk add --no-cache openssl busybox-extras \
 && printf '.prom:text/plain\n' > /etc/httpd.conf
COPY probe.sh /usr/local/bin/probe.sh
USER 65534:65534
EXPOSE 9101
ENTRYPOINT ["/bin/sh", "/usr/local/bin/probe.sh"]
