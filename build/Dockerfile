# Supply a digest-pinned Go builder from an approved registry.
ARG GO_IMAGE
FROM ${GO_IMAGE} AS build
WORKDIR /src
ARG GOPROXY=https://proxy.golang.org
ARG GOSUMDB=sum.golang.org
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY cmd ./cmd
COPY internal ./internal
RUN mkdir -p /out/tmp && chmod 1777 /out/tmp \
 && go build -mod=readonly -trimpath -o /out/api ./cmd/api \
 && go build -mod=readonly -trimpath -o /out/worker ./cmd/worker
FROM scratch
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /out/ /
USER 65532:65532
EXPOSE 8443
ENTRYPOINT ["/api"]
