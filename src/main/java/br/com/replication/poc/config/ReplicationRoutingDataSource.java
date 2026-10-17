package br.com.replication.poc.config;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.datasource.AbstractDataSource;
import org.springframework.transaction.support.TransactionSynchronizationManager;

import java.sql.Connection;
import java.sql.SQLException;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Roteia por transacao: {@code readOnly=true} vai para um standby (round-robin), o resto vai para o
 * primary atual. Os papeis vem de {@link ClusterTopology}, entao um failover e acompanhado sozinho.
 *
 * Precisa ficar atras de um LazyConnectionDataSourceProxy: o flag readOnly da transacao so e
 * publicado depois que o JpaTransactionManager abre a transacao.
 */
public class ReplicationRoutingDataSource extends AbstractDataSource {

    private static final Logger log = LoggerFactory.getLogger(ReplicationRoutingDataSource.class);
    // SQLState classe 08 = falha de conexao: o Hibernate traduz para DataAccessResourceFailureException (503).
    private static final String CONNECTION_FAILURE = "08001";

    private final ClusterTopology topology;
    private final AtomicInteger counter = new AtomicInteger();

    public ReplicationRoutingDataSource(ClusterTopology topology) {
        this.topology = topology;
    }

    @Override
    public Connection getConnection() throws SQLException {
        if (!TransactionSynchronizationManager.isCurrentTransactionReadOnly()) {
            return connectToPrimary("WRITE");
        }

        List<ClusterNode> standbys = topology.standbys();
        int size = standbys.size();
        int start = Math.floorMod(counter.getAndIncrement(), Math.max(size, 1));
        for (int i = 0; i < size; i++) {
            ClusterNode node = standbys.get((start + i) % size);
            try {
                return connect(node, "READ");
            } catch (SQLException e) {
                topology.markDown(node);
                log.warn("[ROUTING] {} indisponivel ({}); tentando proximo", node.name(), e.getMessage());
            }
        }

        log.warn("[ROUTING] nenhum standby disponivel para READ, fallback para o primary");
        return connectToPrimary("READ");
    }

    @Override
    public Connection getConnection(String username, String password) {
        throw new UnsupportedOperationException("credenciais sao fixas por pool");
    }

    /** Uma segunda tentativa cobre o caso do primary ter acabado de mudar (failover em andamento). */
    private Connection connectToPrimary(String operation) throws SQLException {
        SQLException last = null;
        for (int attempt = 0; attempt < 2; attempt++) {
            ClusterNode primary = topology.primary();
            if (primary == null) {
                topology.refreshIfStale();
                primary = topology.primary();
            }
            if (primary == null) {
                break;
            }
            try {
                return connect(primary, operation);
            } catch (SQLException e) {
                last = e;
                topology.markDown(primary);
                log.warn("[ROUTING] primary {} indisponivel ({}); reavaliando topologia",
                        primary.name(), e.getMessage());
                topology.refreshIfStale();
            }
        }
        throw new SQLException("Nenhum primary disponivel (failover em andamento ou cluster fora)",
                CONNECTION_FAILURE, last);
    }

    private Connection connect(ClusterNode node, String operation) throws SQLException {
        Connection connection = node.pool().getConnection();
        log.info("[ROUTING] {} -> {}", operation, node.name());
        return connection;
    }
}
