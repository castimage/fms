package net.castimage.fms_backend.Config;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertThrows;

/**
 * 会话存储配置测试，未知存储类型启动期拒绝，避免多实例部署静默退回单机内存。
 */
class WebConfigTest {

    @Test
    void knownSessionStoresPass() {
        FmsProperties memory = new FmsProperties();
        memory.setSessionStore("in-memory");
        assertDoesNotThrow(() -> new WebConfig(memory).validateSessionStore());
        memory.setSessionStore("redis");
        assertDoesNotThrow(() -> new WebConfig(memory).validateSessionStore());
    }

    @Test
    void unknownSessionStoreFailsStartup() {
        FmsProperties invalid = new FmsProperties();
        invalid.setSessionStore("redis-cluster");
        assertThrows(IllegalStateException.class, () -> new WebConfig(invalid).validateSessionStore());
    }
}
