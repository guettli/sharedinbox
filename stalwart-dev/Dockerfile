# Stalwart for local development and tests: the stock image plus a store that
# stalwart-dev/provision.sh filled at build time (accounts, dev listeners,
# relaxed auth). Used by ci/main.go (Dagger) and stalwart-dev/start.
#
# Keep the tag in step with production (guettli/gitops,
# k8s/plain/vps/stalwart): a server release can change what the app sees, as
# 1.x did with header forms in Email/get (#1454).
FROM docker.io/stalwartlabs/stalwart:v1.2.2

COPY config.json /etc/stalwart/config.json
COPY provision.sh /usr/local/bin/stalwart-dev-provision
RUN mkdir -p /tmp/stalwart && stalwart-dev-provision

# Base of the JMAP session URLs (apiUrl, uploadUrl, …): the address clients
# reach the server by. Override per run, e.g. http://stalwart:8080 behind a
# Dagger service binding.
ENV STALWART_PUBLIC_URL=http://localhost:8080

EXPOSE 8080 1430 1025 4190
ENTRYPOINT ["stalwart", "--config", "/etc/stalwart/config.json"]
