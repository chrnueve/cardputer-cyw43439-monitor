#!/usr/bin/env python3
# Apply len-guard fix for wl_monitor_radiotap (BCM43439/7.95.75 nexmon).
# Run from inside the czhax repo root.
from pathlib import Path
p = Path('firmware/nexmon/overlay/patches/bcm43439a0/7_95_75_0a0104c/nexmon/src/monitormode.c')
s = p.read_text()
old = """void
wl_monitor_radiotap(struct wl_info *wl, struct wl_rxsts *sts, struct sk_buff *p) {
    struct sk_buff *p_new = pkt_buf_get_skb(wl->wlc->osh, p->len + sizeof(struct nexmon_radiotap_header));
    struct nexmon_radiotap_header *frame;
    struct tsf tsf;

    if (p_new == 0) {
        printf("nexmon: monitor rx pool empty\\n");
        pkt_buf_free_skb(wl->wlc->osh, p, 0);
        return;
    }"""
new = """void
wl_monitor_radiotap(struct wl_info *wl, struct wl_rxsts *sts, struct sk_buff *p) {
    struct sk_buff *p_new;
    struct nexmon_radiotap_header *frame;
    struct tsf tsf;

    /* Guard against short/invalid frames: p->len is uint16, so (p->len - 6)
     * underflows to a huge size and memcpy corrupts memory (firmware trap). */
    if (!wl || !wl->wlc || !wl->wlc->osh || !p || p->len < 6) {
        if (wl && wl->wlc && wl->wlc->osh && p)
            pkt_buf_free_skb(wl->wlc->osh, p, 0);
        return;
    }

    p_new = pkt_buf_get_skb(wl->wlc->osh, p->len + sizeof(struct nexmon_radiotap_header));
    if (p_new == 0) {
        printf("nexmon: monitor rx pool empty\\n");
        pkt_buf_free_skb(wl->wlc->osh, p, 0);
        return;
    }"""
assert old in s, 'old block not found'
s = s.replace(old, new)
old2 = """    if (wl->wlc->wlcif_list->next)
        wl->wlc->wlcif_list->wlif->dev->chained->funcs->xmit(wl->wlc->wlcif_list->wlif->dev, wl->wlc->wlcif_list->wlif->dev->chained, p_new);
    else
        wl->dev->chained->funcs->xmit(wl->dev, wl->dev->chained, p_new);"""
new2 = """    if (wl->wlc->wlcif_list && wl->wlc->wlcif_list->next
            && wl->wlc->wlcif_list->wlif && wl->wlc->wlcif_list->wlif->dev
            && wl->wlc->wlcif_list->wlif->dev->chained) {
        wl->wlc->wlcif_list->wlif->dev->chained->funcs->xmit(wl->wlc->wlcif_list->wlif->dev, wl->wlc->wlcif_list->wlif->dev->chained, p_new);
    } else if (wl->dev && wl->dev->chained) {
        wl->dev->chained->funcs->xmit(wl->dev, wl->dev->chained, p_new);
    } else {
        pkt_buf_free_skb(wl->wlc->osh, p_new, 0);
    }"""
assert old2 in s, 'xmit block not found'
s = s.replace(old2, new2)
p.write_text(s)
print('patched:', p)
