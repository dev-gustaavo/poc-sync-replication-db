package br.com.replication.poc.config;

import com.zaxxer.hikari.HikariDataSource;

import java.net.URI;

public final class ClusterNode {

    public enum Role { UNKNOWN, PRIMARY, STANDBY, DOWN }

    private final String name;
    private final String url;
    private final HikariDataSource pool;
    private volatile Role role = Role.UNKNOWN;

    ClusterNode(String url, HikariDataSource pool) {
        this.name = nameFrom(url);
        this.url = url;
        this.pool = pool;
    }

    private static String nameFrom(String jdbcUrl) {
        URI uri = URI.create(jdbcUrl.substring("jdbc:".length()));
        return "localhost".equals(uri.getHost()) ? uri.getHost() + ":" + uri.getPort() : uri.getHost();
    }

    public String name() {
        return name;
    }

    String url() {
        return url;
    }

    HikariDataSource pool() {
        return pool;
    }

    public Role role() {
        return role;
    }

    void role(Role role) {
        this.role = role;
    }
}
