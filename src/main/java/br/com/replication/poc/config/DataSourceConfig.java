package br.com.replication.poc.config;

import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.jdbc.datasource.LazyConnectionDataSourceProxy;

import javax.sql.DataSource;
import java.sql.Connection;

@Configuration
@EnableConfigurationProperties(ReplicationProperties.class)
public class DataSourceConfig {

    @Bean(destroyMethod = "close")
    public ClusterTopology clusterTopology(ReplicationProperties props) {
        return new ClusterTopology(props);
    }

    @Bean
    public DataSource dataSource(ClusterTopology topology) {
        LazyConnectionDataSourceProxy lazy =
                new LazyConnectionDataSourceProxy(new ReplicationRoutingDataSource(topology));
        // Evita o proxy abrir conexao no boot so para descobrir defaults.
        lazy.setDefaultAutoCommit(true);
        lazy.setDefaultTransactionIsolation(Connection.TRANSACTION_READ_COMMITTED);
        return lazy;
    }
}
