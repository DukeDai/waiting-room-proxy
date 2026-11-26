FROM openresty/openresty:alpine-fat

RUN apk add --no-cache curl

COPY conf/ /usr/local/openresty/nginx/conf/
COPY docker/redis-sentinel.conf /etc/redis/sentinel.conf
COPY docker/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 8080
ENTRYPOINT ["/entrypoint.sh"]
