return require("telescope").register_extension {
	exports = {
		deps = require("docview").dep_picker,
		docs = require("docview").doc_picker
	}
}
