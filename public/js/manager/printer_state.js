// The two canvas-print values core code owns on a page before the printer
// chunk arrives.
//
// The printers themselves - headerPrinter, the backdrop painter, the canvas
// resize watch and the press that opens a window - are a swappable classic
// chunk (public/js/chunks/printer_common.js + backgroundprinter.js). These two
// declarations stay in the core bundle because core code reads them on every
// desk page, whether or not that chunk has loaded yet:
//
//   * headerHeight - the line the desk lays out below a top taskbar or dock.
//     taskbar.js writes it; clothesline.js sizes the rail's band from it;
//     windows/02_fit.js reads it.
//   * appPosition - the hit areas the canvas printers push and the clothesline
//     reads for its press. It starts empty and only ever holds clothes until
//     the paint chunk (or a layout printer) fills it.
//
// Only declarations live here, so a change to a printer still swaps the chunk
// instead of forcing the core bundle to reload.

var headerHeight = 0;
var appPosition = [];
