package com.sonarqube.poc;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

class AppTest {
  @Test
  void healthEndpointReturnsOk() {
    assertEquals("{\"service\":\"java-app\",\"status\":\"ok\"}", App.buildHealthResponse());
  }

  @Test
  void greetSanitizesInput() {
    String resp = App.greet("alice<script>");
    assertTrue(resp.contains("hello alicescript"));
  }
}
