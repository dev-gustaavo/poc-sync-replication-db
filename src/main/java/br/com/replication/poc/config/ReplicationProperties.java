package br.com.replication.poc.config;

import org.springframework.boot.context.properties.ConfigurationProperties;

import java.util.List;

/**
 * Todos os nos do cluster. Quem e leader/follower NAO e configurado: a API descobre em runtime
 * (pg_is_in_recovery), entao um failover nao exige redeploy.
 */
@ConfigurationProperties("app.datasource")
public record ReplicationProperties(
        List<String> nodeUrls,
        String username,
        String password
) {
}
