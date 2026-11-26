#!/bin/sh
set -e

# allow overriding ports through the environment
HTTP_PORT="${WR_HTTP_PORT:-8080}"
UPSTREAM_PORT="${WR_UPSTREAM_PORT:-8090}"

perl -pi -e "s/listen 8080;/listen ${HTTP_PORT};/" /usr/local/openresty/nginx/conf/nginx.conf
perl -pi -e "s/listen 8090;/listen ${UPSTREAM_PORT};/" /usr/local/openresty/nginx/conf/nginx.conf
perl -pi -e "s|http://127.0.0.1:8090|http://127.0.0.1:${UPSTREAM_PORT}|" /usr/local/openresty/nginx/conf/nginx.conf

mkdir -p /usr/local/openresty/nginx/logs
exec openresty -g 'daemon off;'
