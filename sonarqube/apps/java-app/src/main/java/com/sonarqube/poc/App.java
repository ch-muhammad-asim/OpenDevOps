package com.sonarqube.poc;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.Executors;

public class App {
  private static final int DEFAULT_PORT = 8080;

  public static String buildHealthResponse() {
    return "{\"service\":\"java-app\",\"status\":\"ok\"}";
  }

  public static String greet(String name) {
    String safeName = (name == null || name.isBlank()) ? "world" : name.replaceAll("[^a-zA-Z0-9_-]", "");
    return "{\"service\":\"java-app\",\"greeting\":\"hello " + safeName + "\"}";
  }

  public static void main(String[] args) throws IOException {
    int port = Integer.parseInt(System.getenv().getOrDefault("PORT", String.valueOf(DEFAULT_PORT)));
    HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
    server.createContext("/health", exchange -> sendJson(exchange, 200, buildHealthResponse()));
    server.createContext("/", exchange -> {
      String query = exchange.getRequestURI().getQuery();
      String name = extractParam(query, "name");
      sendJson(exchange, 200, greet(name));
    });
    server.setExecutor(Executors.newVirtualThreadPerTaskExecutor());
    server.start();
  }

  private static String extractParam(String query, String key) {
    if (query == null || query.isEmpty()) {
      return null;
    }
    for (String pair : query.split("&")) {
      String[] kv = pair.split("=", 2);
      if (kv.length == 2 && key.equals(kv[0])) {
        return kv[1];
      }
    }
    return null;
  }

  private static void sendJson(HttpExchange exchange, int status, String body) throws IOException {
    byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
    exchange.getResponseHeaders().set("Content-Type", "application/json");
    exchange.sendResponseHeaders(status, bytes.length);
    try (OutputStream os = exchange.getResponseBody()) {
      os.write(bytes);
    }
  }
}
