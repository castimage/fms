package net.castimage.fms_backend.Service;

import com.alibaba.fastjson2.JSON;
import com.baomidou.mybatisplus.core.MybatisConfiguration;
import com.baomidou.mybatisplus.core.metadata.TableInfoHelper;
import net.castimage.fms_backend.Mapper.AssetMapper;
import net.castimage.fms_backend.Mapper.AuthFunctionMapper;
import net.castimage.fms_backend.Mapper.DepreciationRunMapper;
import net.castimage.fms_backend.Mapper.UserOrgScopeMapper;
import net.castimage.fms_backend.Mapper.VoucherLineMapper;
import net.castimage.fms_backend.Mapper.VoucherMapper;
import net.castimage.fms_backend.Model.entity.Asset;
import net.castimage.fms_backend.Model.entity.DepreciationRun;
import net.castimage.fms_backend.Service.impl.FaServiceImpl;
import net.castimage.fms_backend.Utils.JwtRole;
import net.castimage.fms_backend.Utils.RequestContext;
import net.castimage.fms_backend.Utils.UuidV7;
import org.apache.ibatis.builder.MapperBuilderAssistant;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;
import org.mockito.InOrder;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/** 折旧重复执行幂等测试：有效批次存在时返回既有结果，资产累计与批次写入只执行一次。 */
class FaServiceImplTest {

    private static final UUID COMPANY_ID = UuidV7.next();
    private static final String PERIOD = "2026-11";

    private AssetMapper assetMapper;
    private DepreciationRunMapper depreciationRunMapper;
    private FaServiceImpl service;

    @BeforeAll
    static void initTableInfo() {
        MapperBuilderAssistant assistant = new MapperBuilderAssistant(new MybatisConfiguration(), "");
        TableInfoHelper.initTableInfo(assistant, Asset.class);
        TableInfoHelper.initTableInfo(assistant, DepreciationRun.class);
    }

    @BeforeEach
    void setUp() {
        assetMapper = mock(AssetMapper.class);
        depreciationRunMapper = mock(DepreciationRunMapper.class);
        service = new FaServiceImpl(
                assetMapper, depreciationRunMapper, mock(AuthFunctionMapper.class),
                mock(UserOrgScopeMapper.class), mock(VoucherMapper.class), mock(VoucherLineMapper.class));
        RequestContext.set(new RequestContext(UuidV7.next(), JwtRole.OPERATOR, null, null, "t"));
    }

    @AfterEach
    void tearDown() {
        RequestContext.clear();
    }

    private Asset asset() {
        Asset asset = mock(Asset.class);
        when(asset.getId()).thenReturn(UuidV7.next());
        when(asset.getAssetCode()).thenReturn("FA-001");
        when(asset.getCategory()).thenReturn("电子设备");
        when(asset.getOriginalValue()).thenReturn(new BigDecimal("12000.00"));
        when(asset.getResidualValue()).thenReturn(BigDecimal.ZERO);
        when(asset.getAccumulatedDepreciation()).thenReturn(BigDecimal.ZERO);
        when(asset.getLifeMonths()).thenReturn(12);
        when(asset.getDepreciationMethod()).thenReturn("STRAIGHT_LINE");
        when(asset.getStartDate()).thenReturn(LocalDate.of(2026, 1, 1));
        when(asset.getStatus()).thenReturn("ACTIVE");
        return asset;
    }

    @Test
    void existingDraftReturnsOriginalCountWithoutTouchingAssets() {
        DepreciationRun existing = new DepreciationRun();
        existing.setId(UuidV7.next());
        existing.setCompanyId(COMPANY_ID);
        existing.setPeriod(PERIOD);
        existing.setStatus("DRAFT");
        existing.setLines("[{\"asset_id\":\"a\"},{\"asset_id\":\"b\"}]");
        when(depreciationRunMapper.lockDepreciationPeriod(COMPANY_ID, PERIOD)).thenReturn(1);
        when(depreciationRunMapper.selectByCompanyPeriod(COMPANY_ID, PERIOD, null)).thenReturn(existing);

        long count = service.runDepreciation(COMPANY_ID, PERIOD);

        assertEquals(2, count);
        InOrder order = inOrder(depreciationRunMapper);
        order.verify(depreciationRunMapper).lockDepreciationPeriod(COMPANY_ID, PERIOD);
        order.verify(depreciationRunMapper).selectByCompanyPeriod(COMPANY_ID, PERIOD, null);
        verify(assetMapper, never()).selectList(any());
        verify(assetMapper, never()).updateById(any(Asset.class));
        verify(depreciationRunMapper, never()).insertRun(any(DepreciationRun.class));
    }

    @Test
    void noExistingRunAppliesAssetOnlyOnce() throws Exception {
        Asset asset = asset();
        when(depreciationRunMapper.lockDepreciationPeriod(COMPANY_ID, PERIOD)).thenReturn(1);
        when(depreciationRunMapper.selectByCompanyPeriod(COMPANY_ID, PERIOD, null)).thenReturn(null);
        when(assetMapper.selectList(any())).thenReturn(List.of(asset));
        when(assetMapper.updateById(any(Asset.class))).thenReturn(1);
        when(depreciationRunMapper.insertRun(any(DepreciationRun.class))).thenReturn(1);

        long count = service.runDepreciation(COMPANY_ID, PERIOD);

        assertEquals(1, count);
        ArgumentCaptor<Asset> assetCaptor = ArgumentCaptor.forClass(Asset.class);
        verify(assetMapper).updateById(assetCaptor.capture());
        assertEquals(new BigDecimal("1000.00"), assetCaptor.getValue().getAccumulatedDepreciation());
        assertEquals("DEPRECIATING", assetCaptor.getValue().getStatus());
        ArgumentCaptor<DepreciationRun> runCaptor = ArgumentCaptor.forClass(DepreciationRun.class);
        verify(depreciationRunMapper).insertRun(runCaptor.capture());
        assertEquals(1, JSON.parseArray(runCaptor.getValue().getLines()).size());
    }
}
