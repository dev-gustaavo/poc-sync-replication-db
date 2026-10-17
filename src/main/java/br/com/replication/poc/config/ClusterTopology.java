package br.com.replication.poc.config;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.List;
import java.util.Properties;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

/**
 * Descobre quem e primary e quem e standby perguntando a cada no ({@code pg_is_in_recovery()}).
 * Atualiza em background e sob demanda quando uma conexao falha, entao a API acompanha um failover
 * sem reiniciar.
 */
public class ClusterTopology implements AutoCloseable {

    private static final Logger log = LoggerFactory.getLogger(ClusterTopology.class);

    private static final long REFRESH_INTERVAL_SECONDS = 2;
    private static final long MIN_ON_DEMAND_GAP_MS = 300;

    private final List<ClusterNode> nodes;
    private final Properties probeProps = new Properties();
    private final ScheduledExecutorService scheduler =
            Executors.newSingleThreadScheduledExecutor(r -> {
                Thread t = new Thread(r, "cluster-topology");
                t.setDaemon(true);
                return t;
            });

    private volatile ClusterNode primary;
    private volatile long lastRefresh;

    public ClusterTopology(ReplicationProperties props) {
        this.nodes = props.nodeUrls().stream()
                .map(url -> new ClusterNode(url, pool(url, props)))
                .toList();
        probeProps.setProperty("user", props.username());
        probeProps.setProperty("password", props.password());
        probeProps.setProperty("connectTimeout", "1");
        probeProps.setProperty("socketTimeout", "2");

        refresh();
        scheduler.scheduleWithFixedDelay(this::refreshQuietly,
                REFRESH_INTERVAL_SECONDS, REFRESH_INTERVAL_SECONDS, TimeUnit.SECONDS);
    }

    private static HikariDataSource pool(String url, ReplicationProperties props) {
        HikariConfig config = new HikariConfig();
        config.setPoolName(url);
        config.setJdbcUrl(url);
        config.setUsername(props.username());
        config.setPassword(props.password());
        // No morto nao pode segurar a requisicao: falha rapido e o roteador tenta outro.
        config.setConnectionTimeout(3_000);
        config.setMaximumPoolSize(10);
        config.setMinimumIdle(1);
        // Nao derruba o boot se um no estiver fora.
        config.setInitializationFailTimeout(-1);
        return new HikariDataSource(config);
    }

    /** Primary conhecido, ou null se nenhum no atualmente aceita escrita. */
    public ClusterNode primary() {
        return primary;
    }

    /** Visao atual de todos os nos (para o endpoint /cluster). */
    public List<ClusterNode> nodes() {
        return nodes;
    }

    public List<ClusterNode> standbys() {
        return nodes.stream().filter(n -> n.role() == ClusterNode.Role.STANDBY).toList();
    }

    /** Chamado quando uma conexao ao no falha: tira o no de circulacao ate o proximo probe. */
    public void markDown(ClusterNode node) {
        transition(node, ClusterNode.Role.DOWN);
        if (primary == node) {
            primary = null;
        }
    }

    public void refreshIfStale() {
        if (System.currentTimeMillis() - lastRefresh > MIN_ON_DEMAND_GAP_MS) {
            refresh();
        }
    }

    public synchronized void refresh() {
        List<ClusterNode.Role> roles = nodes.parallelStream().map(this::probe).toList();

        ClusterNode chosen = null;
        for (int i = 0; i < nodes.size(); i++) {
            ClusterNode node = nodes.get(i);
            ClusterNode.Role role = roles.get(i);
            if (role != ClusterNode.Role.PRIMARY) {
                transition(node, role);
                continue;
            }
            if (chosen == null || node == primary) {
                // Mantem o primary atual se continuar valido (evita flip-flop em split-brain).
                if (chosen != null) {
                    transition(chosen, ClusterNode.Role.DOWN);
                }
                chosen = node;
                transition(node, ClusterNode.Role.PRIMARY);
            } else {
                log.error("[TOPOLOGY] SPLIT-BRAIN: {} tambem se diz primary; ignorando-o", node.name());
                transition(node, ClusterNode.Role.DOWN);
            }
        }
        primary = chosen;
        lastRefresh = System.currentTimeMillis();
    }

    private void refreshQuietly() {
        try {
            refresh();
        } catch (RuntimeException e) {
            log.warn("[TOPOLOGY] falha ao atualizar topologia: {}", e.getMessage());
        }
    }

    private ClusterNode.Role probe(ClusterNode node) {
        try (Connection c = DriverManager.getConnection(node.url(), probeProps);
             Statement s = c.createStatement();
             ResultSet rs = s.executeQuery("SELECT pg_is_in_recovery()")) {
            rs.next();
            return rs.getBoolean(1) ? ClusterNode.Role.STANDBY : ClusterNode.Role.PRIMARY;
        } catch (SQLException e) {
            return ClusterNode.Role.DOWN;
        }
    }

    private void transition(ClusterNode node, ClusterNode.Role next) {
        ClusterNode.Role previous = node.role();
        if (previous != next) {
            node.role(next);
            log.info("[TOPOLOGY] {}: {} -> {}", node.name(), previous, next);
        }
    }

    @Override
    public void close() {
        scheduler.shutdownNow();
        nodes.forEach(n -> n.pool().close());
    }
}
