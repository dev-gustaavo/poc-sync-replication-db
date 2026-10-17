package br.com.replication.poc.service;

import br.com.replication.poc.exception.ProductNotFoundException;
import br.com.replication.poc.model.Product;
import br.com.replication.poc.repository.ProductRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.math.BigDecimal;
import java.util.List;

@Service
public class ProductService {

    private final ProductRepository repository;

    public ProductService(ProductRepository repository) {
        this.repository = repository;
    }

    @Transactional
    public Product create(String name, BigDecimal price) {
        return repository.save(new Product(name, price));
    }

    @Transactional(readOnly = true)
    public List<Product> findAll() {
        return repository.findAll();
    }

    @Transactional
    public Product update(Long id, String name, BigDecimal price) {
        Product product = repository.findById(id)
                .orElseThrow(() -> new ProductNotFoundException(id));
        product.update(name, price);
        return product;
    }

    @Transactional
    public void delete(Long id) {
        if (!repository.existsById(id)) {
            throw new ProductNotFoundException(id);
        }
        repository.deleteById(id);
    }

    /** Um unico DELETE na tabela inteira (uma transacao, um commit sincrono). */
    @Transactional
    public void deleteAll() {
        repository.deleteAllInBatch();
    }
}
