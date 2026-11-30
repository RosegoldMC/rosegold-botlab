I've got an oak tree farm on CivMC and want a bot for it in Crystal, using rosegold-civmc and the rosegold-skills build-bot skill. Put it in `src/tree_farm.cr`.

When the bot starts it's standing at {{START}}, on a glass-pane walkway that runs south. Three rows of five oaks run east from it: the first row starts where it's standing, the others 4 and 8 blocks south. In each row the trees are 4 apart, the first one 4 blocks east of the walkway, and each grows out of a dirt block set into the glass-pane row. Every trunk is 5 logs tall, and the leaves are still on. A second walkway joins the far ends of the rows 24 blocks east. The rows only connect through those two end walkways; between them is open air over a pit the bot can't climb out of.

Cut down every tree, replant a sapling on each dirt block, and don't break any glass. The bot has an iron axe, saplings and bread. When it's done, print DONE and log off.
