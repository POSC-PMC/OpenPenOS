SECTIONS {
	/DISCARD/ : {
		*(.discard)
		*(.discard.*)
		*(.eh_frame)
		*(.eh_frame_hdr)
		*(.ARM.attributes)
	}
}
