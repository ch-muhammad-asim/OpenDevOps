FROM golang:1.23-alpine AS build
WORKDIR /app
COPY go.mod .
COPY main.go main_test.go ./
RUN go test ./... && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /go-app .

FROM alpine:3.21
RUN addgroup -S app && adduser -S -G app app
WORKDIR /app
COPY --from=build /go-app /app/go-app
USER app
EXPOSE 8080
ENTRYPOINT ["/app/go-app"]
