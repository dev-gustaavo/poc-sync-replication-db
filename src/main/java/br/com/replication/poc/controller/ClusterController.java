package br.com.replication.poc.controller;

import br.com.replication.poc.config.ClusterTopology;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.List;

/** Topologia como a API a enxerga agora (papel de cada no, descoberto via pg_is_in_recovery). */
@RestController
@RequestMapping("/cluster")
public class ClusterController {

    public record NodeView(String node, String role) {
    }

    private final ClusterTopology topology;

    public ClusterController(ClusterTopology topology) {
        this.topology = topology;
    }

    @GetMapping
    public List<NodeView> nodes() {
        return topology.nodes().stream()
                .map(n -> new NodeView(n.name(), n.role().name()))
                .toList();
    }
}
