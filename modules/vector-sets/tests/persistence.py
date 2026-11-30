from test import TestCase, fill_redis_with_vectors, generate_random_vector
import random
import time

class HNSWPersistence(TestCase):
    def getname(self):
        return "HNSW Persistence"

    def estimated_runtime(self):
        return 30

    def _verify_results(self, key, dim, query_vec, reduced_dim=None):
        """Run a query and return results dict"""
        k = 10
        args = ['VSIM', key]

        if reduced_dim:
            args.extend(['VALUES', dim])
            args.extend([str(x) for x in query_vec])
        else:
            args.extend(['VALUES', dim])
            args.extend([str(x) for x in query_vec])

        args.extend(['COUNT', k, 'WITHSCORES'])
        results = self.redis.execute_command(*args)

        results_dict = {}
        for i in range(0, len(results), 2):
            key = results[i].decode()
            score = float(results[i+1])
            results_dict[key] = score
        return results_dict

    def test(self):
        # Setup dimensions
        dim = 128
        reduced_dim = 32
        count = 5000
        random.seed(42)

        # Create two datasets - one normal and one with dimension reduction
        normal_data = fill_redis_with_vectors(self.redis, f"{self.test_key}:normal", count, dim)
        projected_data = fill_redis_with_vectors(self.redis, f"{self.test_key}:projected",
                                               count, dim, reduced_dim)

        # Generate query vectors we'll use before and after reload
        query_vec_normal = generate_random_vector(dim)
        query_vec_projected = generate_random_vector(dim)

        # Get initial results for both sets
        initial_normal = self._verify_results(f"{self.test_key}:normal", 
                                            dim, query_vec_normal)
        initial_projected = self._verify_results(f"{self.test_key}:projected", 
                                               dim, query_vec_projected, reduced_dim)

        # Force Redis to save and reload the dataset
        self.redis.execute_command('DEBUG', 'RELOAD')

        # Verify results after reload
        reloaded_normal = self._verify_results(f"{self.test_key}:normal", 
                                             dim, query_vec_normal)
        reloaded_projected = self._verify_results(f"{self.test_key}:projected", 
                                                dim, query_vec_projected, reduced_dim)

        # Verify normal vectors results
        assert len(initial_normal) == len(reloaded_normal), \
            "Normal vectors: Result count mismatch before/after reload"

        for key in initial_normal:
            assert key in reloaded_normal, f"Normal vectors: Missing item after reload: {key}"
            assert abs(initial_normal[key] - reloaded_normal[key]) < 0.0001, \
                f"Normal vectors: Score mismatch for {key}: " + \
                f"before={initial_normal[key]:.6f}, after={reloaded_normal[key]:.6f}"

        # Verify projected vectors results
        assert len(initial_projected) == len(reloaded_projected), \
            "Projected vectors: Result count mismatch before/after reload"

        for key in initial_projected:
            assert key in reloaded_projected, \
                f"Projected vectors: Missing item after reload: {key}"
            assert abs(initial_projected[key] - reloaded_projected[key]) < 0.0001, \
                f"Projected vectors: Score mismatch for {key}: " + \
                f"before={initial_projected[key]:.6f}, after={reloaded_projected[key]:.6f}"

        self.redis.delete(f"{self.test_key}:normal")
        self.redis.delete(f"{self.test_key}:projected")


class VADDExistingMemberPersistence(TestCase):
    """An update of an existing member must survive AOF replay.

    VADD replies false when the member already exists, because the
    cardinality did not grow. The vector and attributes are replaced
    anyway, so the command must still be propagated to the AOF.
    """

    def getname(self):
        return "[regression] VADD existing member update persistence"

    def estimated_runtime(self):
        return 1.0

    def _replace(self, values, revision):
        return self.redis.execute_command(
            'VADD', self.test_key, 'VALUES', 3,
            *[str(v) for v in values], 'member', 'NOQUANT',
            'SETATTR', f'{{"revision":{revision}}}')

    def _read(self):
        emb = [float(x) for x in self.redis.execute_command('VEMB', self.test_key, 'member')]
        attrib = self.redis.execute_command('VGETATTR', self.test_key, 'member')
        if isinstance(attrib, bytes):
            attrib = attrib.decode()
        return emb, attrib

    def _wait_for_aof(self):
        # `aof_rewrite_scheduled` must be zero as well: enabling the AOF while
        # a background save is running only schedules the initial rewrite.
        for _ in range(100):
            info = self.redis.info('persistence')
            if (info.get('aof_enabled') == 1 and
                    info.get('aof_rewrite_in_progress') == 0 and
                    info.get('aof_rewrite_scheduled') == 0):
                return
            time.sleep(0.1)
        raise AssertionError('AOF was not enabled in time')

    def test(self):
        # This test needs AOF replay: DEBUG LOADAOF replays the AOF only.
        old_appendonly = self.redis.config_get('appendonly')['appendonly']
        self.redis.config_set('appendonly', 'yes')
        try:
            self._wait_for_aof()

            # The first insert grows the set, the replacement does not.
            assert self._replace([1, 0, 0], 1) == 1, "first VADD should report growth"
            assert self.redis.execute_command('PEXPIRE', self.test_key, 3600000) == 1
            assert self._replace([0, 1, 0], 2) == 0, "existing VADD should not report growth"

            # The update is visible before the reload...
            emb, attrib = self._read()
            assert emb == [0.0, 1.0, 0.0], f"unexpected vector before reload: {emb}"
            assert attrib == '{"revision":2}', f"unexpected attribute before reload: {attrib}"

            # ...and must survive AOF replay.
            self.redis.execute_command('DEBUG', 'LOADAOF')

            emb, attrib = self._read()
            assert emb == [0.0, 1.0, 0.0], f"stale vector after AOF reload: {emb}"
            assert attrib == '{"revision":2}', f"stale attribute after AOF reload: {attrib}"
            assert self.redis.execute_command('PTTL', self.test_key) > 0, "TTL lost after reload"
        finally:
            self.redis.config_set('appendonly', old_appendonly)
