- Two awls with the same pid, in containers that share one state folder, no longer use one session view: each model could read the other's
  conversation there. An awl also no longer removes the view of one that runs in another container.
