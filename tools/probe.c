// Read-only: print the descriptors of a Fresco Logic FL2000 (1d5c:2000). No register access.
#include <libusb.h>
#include <stdio.h>

int main(void) {
    libusb_context *ctx;
    if (libusb_init(&ctx)) return 1;
    libusb_device **list;
    ssize_t n = libusb_get_device_list(ctx, &list);
    int found = 0;
    for (ssize_t i = 0; i < n; i++) {
        struct libusb_device_descriptor d;
        libusb_get_device_descriptor(list[i], &d);
        if (d.idVendor != 0x1d5c || d.idProduct != 0x2000) continue;
        found++;
        printf("FL2000 %04x:%04x bcdDevice=%04x class=%02x speed=%d bus=%d addr=%d\n", d.idVendor,
               d.idProduct, d.bcdDevice, d.bDeviceClass, libusb_get_device_speed(list[i]),
               libusb_get_bus_number(list[i]), libusb_get_device_address(list[i]));
        struct libusb_config_descriptor *c;
        if (libusb_get_active_config_descriptor(list[i], &c)) { puts("no config"); continue; }
        for (int a = 0; a < c->bNumInterfaces; a++) {
            const struct libusb_interface *itf = &c->interface[a];
            for (int s = 0; s < itf->num_altsetting; s++) {
                const struct libusb_interface_descriptor *id = &itf->altsetting[s];
                printf("  interface %d alt %d class=%02x sub=%02x proto=%02x endpoints=%d\n",
                       id->bInterfaceNumber, id->bAlternateSetting, id->bInterfaceClass,
                       id->bInterfaceSubClass, id->bInterfaceProtocol, id->bNumEndpoints);
                for (int e = 0; e < id->bNumEndpoints; e++) {
                    const struct libusb_endpoint_descriptor *ep = &id->endpoint[e];
                    printf("    ep 0x%02x %s maxpkt=%d interval=%d\n", ep->bEndpointAddress,
                           (ep->bmAttributes & 3) == 2 ? "bulk" : (ep->bmAttributes & 3) == 3 ? "interrupt" : "other",
                           ep->wMaxPacketSize, ep->bInterval);
                }
            }
        }
        libusb_free_config_descriptor(c);
    }
    if (!found) puts("no FL2000 found");
    libusb_free_device_list(list, 1);
    libusb_exit(ctx);
    return found ? 0 : 2;
}
