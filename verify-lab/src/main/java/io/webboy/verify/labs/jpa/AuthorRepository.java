package io.webboy.verify.labs.jpa;

import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;

import java.util.List;

public interface AuthorRepository extends JpaRepository<Author, Long> {

    @Query("select distinct a from Author a left join fetch a.books")
    List<Author> findAllWithBooks();

    /** API-05: DataLoader が集めた ID 群を一度に取得する。 */
    @Query("select distinct a from Author a left join fetch a.books where a.id in :ids")
    List<Author> findAllWithBooks(@org.springframework.data.repository.query.Param("ids") List<Long> ids);
}
