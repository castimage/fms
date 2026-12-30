package net.castimage.fms_backend.Service;

import com.baomidou.mybatisplus.core.MybatisConfiguration;
import com.baomidou.mybatisplus.core.metadata.TableInfoHelper;
import net.castimage.fms_backend.Mapper.ApInvoiceMapper;
import net.castimage.fms_backend.Mapper.AuthFunctionMapper;
import net.castimage.fms_backend.Mapper.PaymentAllocationMapper;
import net.castimage.fms_backend.Mapper.PaymentMapper;
import net.castimage.fms_backend.Mapper.ReconciliationLineMapper;
import net.castimage.fms_backend.Mapper.ReconciliationMapper;
import net.castimage.fms_backend.Mapper.SupplierMapper;
import net.castimage.fms_backend.Model.dto.PaymentAllocateRequest;
import net.castimage.fms_backend.Model.entity.ApInvoice;
import net.castimage.fms_backend.Model.entity.Payment;
import net.castimage.fms_backend.Model.entity.PaymentAllocation;
import net.castimage.fms_backend.Model.vo.AllocationView;
import net.castimage.fms_backend.Service.impl.ApServiceImpl;
import net.castimage.fms_backend.Utils.JwtRole;
import net.castimage.fms_backend.Utils.RequestContext;
import net.castimage.fms_backend.Utils.UuidV7;
import org.apache.ibatis.builder.MapperBuilderAssistant;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.mockito.InOrder;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

/** 应付多发票核销的加锁顺序测试，验证按发票 id 升序加锁后再读取累计金额。 */
class ApServiceImplTest {

    private static final UUID COMPANY_ID = UuidV7.next();
    private static final UUID PAYMENT_ID = UuidV7.next();

    private ApInvoiceMapper apInvoiceMapper;
    private PaymentMapper paymentMapper;
    private PaymentAllocationMapper paymentAllocationMapper;
    private ApServiceImpl service;

    @BeforeAll
    static void initTableInfo() {
        MapperBuilderAssistant assistant = new MapperBuilderAssistant(new MybatisConfiguration(), "");
        TableInfoHelper.initTableInfo(assistant, ApInvoice.class);
        TableInfoHelper.initTableInfo(assistant, Payment.class);
        TableInfoHelper.initTableInfo(assistant, PaymentAllocation.class);
    }

    @BeforeEach
    void setUp() {
        apInvoiceMapper = mock(ApInvoiceMapper.class);
        paymentMapper = mock(PaymentMapper.class);
        paymentAllocationMapper = mock(PaymentAllocationMapper.class);
        service = new ApServiceImpl(
                mock(SupplierMapper.class), apInvoiceMapper, paymentMapper, paymentAllocationMapper,
                mock(ReconciliationMapper.class), mock(ReconciliationLineMapper.class),
                mock(AuthFunctionMapper.class), mock(net.castimage.fms_backend.Service.VoucherLinkService.class));
        RequestContext.set(new RequestContext(UuidV7.next(), JwtRole.OPERATOR, null, null, "t"));
    }

    @AfterEach
    void tearDown() {
        RequestContext.clear();
    }

    private Payment payment(String amount) {
        Payment p = mock(Payment.class);
        when(p.getCompanyId()).thenReturn(COMPANY_ID);
        when(p.getStatus()).thenReturn("PAID");
        when(p.getAmount()).thenReturn(new BigDecimal(amount));
        return p;
    }

    private ApInvoice invoice(UUID id, String total) {
        ApInvoice inv = mock(ApInvoice.class);
        when(inv.getId()).thenReturn(id);
        when(inv.getCompanyId()).thenReturn(COMPANY_ID);
        when(inv.getStatus()).thenReturn("ISSUED");
        when(inv.getTotal()).thenReturn(new BigDecimal(total));
        when(inv.getInvoiceNo()).thenReturn("AP-2026-" + id.toString().substring(0, 4));
        when(inv.getInvoiceDate()).thenReturn(LocalDate.now());
        return inv;
    }

    @Test
    void allocateLocksInvoicesInAscendingIdOrder() {
        UUID low = UuidV7.next();
        UUID high = UuidV7.next();
        if (low.compareTo(high) > 0) {
            UUID tmp = low;
            low = high;
            high = tmp;
        }
        Payment payment = payment("250.00");
        ApInvoice lowInvoice = invoice(low, "1000.00");
        ApInvoice highInvoice = invoice(high, "1000.00");
        when(paymentMapper.selectByIdForUpdate(PAYMENT_ID)).thenReturn(payment);
        when(apInvoiceMapper.selectByIdForUpdate(low)).thenReturn(lowInvoice);
        when(apInvoiceMapper.selectByIdForUpdate(high)).thenReturn(highInvoice);
        when(paymentAllocationMapper.selectPaidSumByInvoice(any())).thenReturn(BigDecimal.ZERO);
        when(apInvoiceMapper.update(any(), any())).thenReturn(1);
        when(paymentMapper.update(any(), any())).thenReturn(1);

        List<AllocationView> result = service.allocate(PAYMENT_ID, List.of(
                new PaymentAllocateRequest(high, new BigDecimal("150.00")),
                new PaymentAllocateRequest(low, new BigDecimal("100.00"))));

        assertEquals(2, result.size());
        InOrder order = inOrder(paymentMapper, apInvoiceMapper, paymentAllocationMapper);
        order.verify(paymentMapper).selectByIdForUpdate(PAYMENT_ID);
        order.verify(apInvoiceMapper).selectByIdForUpdate(low);
        order.verify(apInvoiceMapper).selectByIdForUpdate(high);
        order.verify(paymentAllocationMapper).selectPaidSumByInvoice(low);
        verify(paymentAllocationMapper, org.mockito.Mockito.times(2)).insert(any(PaymentAllocation.class));
    }

    @Test
    void unallocateLocksInvoiceBeforeChangingBalance() {
        UUID allocationId = UuidV7.next();
        UUID invoiceId = UuidV7.next();
        PaymentAllocation allocation = mock(PaymentAllocation.class);
        when(allocation.getInvoiceId()).thenReturn(invoiceId);
        when(allocation.getVersion()).thenReturn(0);
        ApInvoice invoice = invoice(invoiceId, "1000.00");
        when(invoice.getStatus()).thenReturn("PARTIAL");
        when(paymentAllocationMapper.selectById(allocationId)).thenReturn(allocation);
        when(apInvoiceMapper.selectByIdForUpdate(invoiceId)).thenReturn(invoice);
        when(paymentAllocationMapper.softDeleteWithVersion(allocationId, 0)).thenReturn(1);
        when(paymentAllocationMapper.selectPaidSumByInvoice(invoiceId)).thenReturn(BigDecimal.ZERO);

        service.unallocate(allocationId);

        InOrder order = inOrder(paymentAllocationMapper, apInvoiceMapper);
        order.verify(paymentAllocationMapper).selectById(allocationId);
        order.verify(apInvoiceMapper).selectByIdForUpdate(invoiceId);
        order.verify(paymentAllocationMapper).softDeleteWithVersion(allocationId, 0);
        order.verify(paymentAllocationMapper).selectPaidSumByInvoice(invoiceId);
        verify(apInvoiceMapper).update(any(), any());
    }
}
